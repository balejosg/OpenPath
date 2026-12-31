// Structured YAML contract tests for CI, Windows Pester, installer-contracts,
// concurrency, and the shared self-hosted Windows runner lock/reset pattern.
import assert from 'node:assert/strict';
import { existsSync, readdirSync } from 'node:fs';
import { resolve } from 'node:path';
import { test } from 'node:test';
import {
  assertAnyStepRunIncludes,
  assertMainPushWithoutPathFilter,
  assertNoStepRunMatches,
  assertNoTriggers,
  assertNoYamlValueMatches,
  assertStepOrder,
  getAllSteps,
  getJob,
  getJobEntries,
  getJobNeeds,
  getRunsOn,
  getSteps,
  getUsedActions,
  hasTrigger,
  readWorkflow,
  requireStep,
} from './helpers/workflow-yaml.mjs';
import { assertUploadsBothRustExecutables, projectRoot, readText } from './support.mjs';

test('delivery contracts run public request regressions before reporting success', () => {
  const ciWorkflow = readWorkflow('.github/workflows/ci.yml');
  const deliveryJob = getJob(ciWorkflow, 'test-delivery-contracts', 'ci.yml');
  const apiPackage = JSON.parse(readText('api/package.json'));

  assert.equal(
    apiPackage.scripts['test:public-requests'],
    'tsx scripts/run-node-test-suite.ts tests/lib/public-request-input.test.ts tests/api-submit-routes.test.ts tests/machine-request-admission.service.test.ts tests/routes/public-requests.test.ts',
    'the API package should expose a focused public request contract suite for CI'
  );
  const publicRequestStep = requireStep(
    deliveryJob,
    (step) => step?.id === 'run-public-request-contracts',
    'ci.yml should give the public request contract step a stable id'
  );
  assert.ok(
    String(publicRequestStep.run ?? '').includes(
      'npm run test:public-requests --workspace=@openpath/api'
    ),
    'ci.yml should run public request contracts in the delivery-contract lane'
  );
  assert.ok(
    getSteps(deliveryJob).some(
      (step) =>
        Object.values(step?.env ?? {}).some((v) =>
          String(v).includes('steps.run-public-request-contracts.outcome')
        ) || String(step?.run ?? '').includes('steps.run-public-request-contracts.outcome')
    ),
    'ci.yml should include public request contracts in the delivery-contract lane outcome'
  );
});

test('delivery contracts run the VM Internet control suites before reporting success', () => {
  const ciWorkflow = readWorkflow('.github/workflows/ci.yml');
  const deliveryJob = getJob(ciWorkflow, 'test-delivery-contracts', 'ci.yml');
  const outcomeScript = String(
    requireStep(deliveryJob, (step) => step?.id === 'job-status', 'ci.yml should record the lane')
      .run ?? ''
  );

  // This control decides whether virtual machines get unfiltered Internet, so its server
  // and panel tests must stop a release, not only turn the coverage workflow red.
  const suites = [
    {
      stepId: 'run-vm-internet-server-contracts',
      workspaces: ['shared', 'domain-db', 'api'],
    },
    { stepId: 'run-vm-internet-panel-contracts', workspaces: ['react-spa'] },
  ];
  for (const { stepId, workspaces } of suites) {
    const step = requireStep(
      deliveryJob,
      (candidate) => candidate?.id === stepId,
      `ci.yml should give the ${stepId} step a stable id`
    );
    for (const workspace of workspaces) {
      assert.ok(
        String(step.run ?? '').includes(
          `npm run test:vm-internet --workspace=@openpath/${workspace}`
        ),
        `${stepId} should run the ${workspace} suite`
      );
      const { scripts } = JSON.parse(readText(`${workspace}/package.json`));
      const files = String(scripts['test:vm-internet'] ?? '').match(/\S+\.test\.tsx?/g) ?? [];
      assert.ok(files.length > 0, `${workspace} should expose a focused test:vm-internet suite`);
      for (const file of files) {
        assert.ok(
          existsSync(resolve(projectRoot, workspace, file)),
          `${workspace} test:vm-internet names a missing file: ${file}`
        );
      }
    }
    assert.ok(
      outcomeScript.includes(`steps.${stepId}.outcome`),
      `ci.yml should include ${stepId} in the delivery-contract lane outcome`
    );
  }
});

test('required Windows CI runs Pester in an untracked child host without success shortcuts', () => {
  const ciWorkflow = readWorkflow('.github/workflows/ci.yml');
  const linuxJob = getJob(ciWorkflow, 'test-linux-dnsmasq', 'ci.yml');
  const runnerPesterWorkflow = readWorkflow('.github/workflows/windows-runner-pester.yml');
  const windowsJob = getJob(runnerPesterWorkflow, 'test-windows', 'windows-runner-pester.yml');
  const windowsHostedJob = getJob(ciWorkflow, 'test-windows-hosted', 'ci.yml');
  const detectJob = getJob(ciWorkflow, 'detect-relevant-changes', 'ci.yml');
  const ciSuccessJob = getJob(ciWorkflow, 'ci-success', 'ci.yml');
  const windowsProcessReporter = readText('tests/e2e/ci/report-windows-processes.ps1');
  const windowsPesterRunnerPath = 'tests/e2e/ci/run-windows-pester-isolated.ps1';
  const windowsRunnerResetPath = 'tests/e2e/ci/reset-self-hosted-windows-runner.ps1';

  assert.ok(
    existsSync(resolve(projectRoot, windowsPesterRunnerPath)),
    'the required Windows lane should use a committed isolated Pester runner helper'
  );
  assert.ok(
    existsSync(resolve(projectRoot, windowsRunnerResetPath)),
    'the required Windows lane should use a committed self-hosted runner reset helper'
  );

  const windowsPesterRunner = readText(windowsPesterRunnerPath);
  const windowsPesterShardPlan = readText('tests/e2e/ci/WindowsPesterShardPlan.psm1');
  const windowsRunnerReset = readText(windowsRunnerResetPath);

  assert.equal(
    detectJob.outputs?.linux_bound,
    '${{ steps.filter.outputs.linux_bound }}',
    'ci.yml should publish a dedicated linux_bound output from Detect Relevant Changes'
  );
  assert.equal(
    detectJob.outputs?.windows_bound,
    '${{ steps.filter.outputs.windows_bound }}',
    'ci.yml should publish a dedicated windows_bound output from Detect Relevant Changes'
  );
  assertAnyStepRunIncludes(
    detectJob,
    'node scripts/select-ci-lanes.mjs',
    'ci.yml should route changed paths through the lane selector'
  );
  assertAnyStepRunIncludes(detectJob, '--workflow ci', 'ci.yml should pass --workflow ci');
  assertAnyStepRunIncludes(
    detectJob,
    '--output "$GITHUB_OUTPUT"',
    'ci.yml should pass --output "$GITHUB_OUTPUT"'
  );

  const diffBaseStep = requireStep(
    detectJob,
    'Resolve push diff base',
    'ci.yml should resolve the push diff base from the last successful run'
  );
  assert.ok(
    diffBaseStep.run.includes('scripts/select-e2e-tests-diff-base.mjs') &&
      diffBaseStep.run.includes('--workflow ci.yml'),
    'ci.yml should resolve the push diff base from ci.yml run history'
  );
  const filterStep = requireStep(
    detectJob,
    (step) => step?.id === 'filter',
    'ci.yml should define the filter step'
  );
  assert.equal(filterStep.env?.PUSH_DIFF_BASE_SHA, '${{ steps.diff-base.outputs.base_sha }}');
  assert.equal(filterStep.env?.PUSH_DIFF_BASE_REASON, '${{ steps.diff-base.outputs.base_reason }}');
  assertNoStepRunMatches(
    detectJob,
    'grep -Eq',
    'the ci detect job should not keep inline lane rules after moving to the selector'
  );
  assertNoYamlValueMatches(
    ciWorkflow,
    'github.event.before',
    'ci.yml must not fall back to the previous push SHA, which drops coverage after failed runs'
  );

  assert.deepEqual(
    getRunsOn(windowsJob),
    ['self-hosted', 'Windows', 'X64', 'openpath', 'openpath-pester'],
    'windows-runner-pester.yml should run the Pester lane on the OpenPath self-hosted Windows runners labelled for it'
  );
  assert.ok(
    !getRunsOn(windowsJob).includes('proxmox'),
    'the Pester lane must not require proxmox, so a part-time runner elsewhere can take shards'
  );
  for (const [, job] of getJobEntries(ciWorkflow)) {
    assert.ok(
      !getRunsOn(job).includes('self-hosted'),
      'ci.yml should not wait for the single self-hosted Windows runner'
    );
    assert.ok(
      !getRunsOn(job).includes('windows-2022'),
      'ci.yml should stop pinning the required Windows Pester lane to windows-2022'
    );
    assert.ok(
      !getRunsOn(job).includes('windows-latest'),
      'ci.yml should avoid windows-latest for the required Windows Pester lane'
    );
  }
  const runWindowsUnitTestsStep = requireStep(
    windowsJob,
    'Run Windows Unit Tests',
    'windows-runner-pester.yml should define the Run Windows Unit Tests step'
  );
  assert.equal(
    runWindowsUnitTestsStep['timeout-minutes'],
    30,
    'windows-runner-pester.yml should cap the required Windows Pester step while leaving enough teardown margin after the isolated Pester timeout'
  );
  assertAnyStepRunIncludes(
    windowsJob,
    '-TimeoutSeconds 1500',
    'the shard budget should fit the slower pool runner'
  );
  assertAnyStepRunIncludes(
    windowsJob,
    '-FileTimeoutSeconds 480',
    'the per-file budget should fit the slowest suite on the slower pool runner'
  );
  assert.ok(
    !getRunsOn(windowsJob).includes('windows-2025'),
    'ci.yml should keep the required Windows Pester lane off windows-2025 once the self-hosted runner is available'
  );
  for (const step of getAllSteps(ciWorkflow)) {
    assert.notEqual(
      step?.with?.['persist-credentials'],
      true,
      'ci.yml should not persist checkout credentials because the required CI lanes do not need authenticated git after checkout'
    );
  }

  assert.equal(
    linuxJob.if,
    "needs.detect-relevant-changes.outputs.linux_bound == 'true'",
    'ci.yml should gate the Linux lane on the dedicated linux_bound output'
  );
  assert.equal(
    linuxJob['timeout-minutes'],
    25,
    'ci.yml should cap the Linux BATS lane so a hung agent test cannot block release evidence indefinitely'
  );
  const linuxCheckout = requireStep(
    linuxJob,
    (step) => step?.uses === 'actions/checkout@v6',
    'ci.yml should keep the Linux lane on actions/checkout@v6'
  );
  assert.equal(
    linuxCheckout.with?.['persist-credentials'],
    false,
    'ci.yml should disable persisted checkout credentials for the Linux lane checkout'
  );

  assert.equal(
    windowsJob.if,
    "needs.detect-relevant-changes.outputs.windows_bound == 'true'",
    'windows-runner-pester.yml should gate the Windows lane on the dedicated windows_bound output'
  );
  const windowsCheckout = requireStep(
    windowsJob,
    (step) => step?.uses === 'actions/checkout@v6',
    'windows-runner-pester.yml should use actions/checkout@v6'
  );
  assert.equal(
    windowsCheckout.with?.['persist-credentials'],
    false,
    'windows-runner-pester.yml should disable persisted checkout credentials for the Windows lane checkout'
  );
  assertNoYamlValueMatches(
    windowsJob,
    'GITHUB_STEP_SUMMARY',
    'windows-runner-pester.yml should avoid inline Windows step summary processing in the required Pester job'
  );
  assert.ok(
    !getAllSteps(ciWorkflow).some((step) => step?.name === 'Upload test results'),
    'ci.yml should keep artifact upload out of the required Windows Pester lane'
  );
  assert.ok(
    !getSteps(windowsJob).some((step) => step?.name === 'Install Pester'),
    'windows-runner-pester.yml should not install Pester in the tracked Actions shell'
  );
  assertAnyStepRunIncludes(
    windowsJob,
    'tests/e2e/ci/run-windows-pester-isolated.ps1',
    'windows-runner-pester.yml should run Windows Pester through the isolated helper'
  );

  assert.deepEqual(
    getRunsOn(windowsHostedJob),
    ['windows-2025'],
    'ci.yml should run the hosted Windows Pester gate on GitHub-hosted Windows capacity'
  );
  assert.ok(
    !getSteps(windowsHostedJob).some((step) => step?.['continue-on-error'] === true) &&
      windowsHostedJob['continue-on-error'] !== true,
    'ci.yml should fail the required hosted Windows Pester gate instead of treating it as advisory'
  );
  assert.equal(
    windowsHostedJob['timeout-minutes'],
    20,
    'ci.yml should keep the hosted Windows gate bounded so genuine stalls fail'
  );
  assert.equal(
    windowsHostedJob.if,
    "needs.detect-relevant-changes.outputs.windows_bound == 'true'",
    'ci.yml should run the hosted Windows gate automatically for Windows-bound changes'
  );
  assertNoYamlValueMatches(
    windowsHostedJob,
    "github.event_name == 'workflow_dispatch'",
    'ci.yml should not leave the hosted Windows gate manual-only after promotion'
  );
  assert.equal(
    windowsHostedJob.outputs?.tests_passed,
    '${{ steps.job-status.outputs.tests_passed }}',
    'ci.yml should publish the hosted Windows Pester outcome for CI Success'
  );
  assertAnyStepRunIncludes(
    windowsHostedJob,
    'tests/e2e/ci/run-windows-pester-isolated.ps1',
    'ci.yml should run isolated Pester in hosted mode'
  );
  assertAnyStepRunIncludes(
    windowsHostedJob,
    '-ResultsPath windows-hosted-results-${{ matrix.shard }}.xml',
    'ci.yml should use distinct result paths per shard'
  );
  assertAnyStepRunIncludes(
    windowsHostedJob,
    '-TimeoutSeconds 840',
    'ci.yml should pass TimeoutSeconds 840'
  );
  assertAnyStepRunIncludes(
    windowsHostedJob,
    '-ShardIndex ${{ matrix.shard }}',
    'ci.yml should pass ShardIndex'
  );
  assertAnyStepRunIncludes(windowsHostedJob, '-ShardCount 8', 'ci.yml should pass ShardCount 8');
  assert.equal(
    windowsHostedJob.name,
    'Windows Agent Tests (Pester, hosted, shard ${{ matrix.shard }}/8)',
    'the hosted job name should report the real shard count'
  );
  assert.deepEqual(
    windowsJob.strategy?.matrix?.shard,
    [1, 2, 3, 4, 5, 6],
    'runner lane should cover six deterministic shards'
  );
  assert.deepEqual(
    windowsHostedJob.strategy?.matrix?.shard,
    [1, 2, 3, 4, 5, 6, 7, 8],
    'hosted gate should cover eight deterministic shards'
  );
  assertAnyStepRunIncludes(
    windowsJob,
    '-ShardIndex ${{ matrix.shard }}',
    'runner lane should pass ShardIndex'
  );
  assertAnyStepRunIncludes(windowsJob, '-ShardCount 6', 'runner lane should pass ShardCount 6');

  const recordOutcomeStep = requireStep(
    windowsHostedJob,
    'Record hosted Windows lane outcome',
    'ci.yml should record an explicit Windows lane outcome instead of trusting needs.test-windows-hosted.result'
  );
  assert.equal(
    recordOutcomeStep.env?.TESTS_PASSED,
    "${{ steps.run-windows-unit-tests.outcome == 'success' && 'true' || 'false' }}",
    'ci.yml should derive the hosted Windows Pester outcome through a stable env var'
  );
  assert.ok(
    recordOutcomeStep.run.includes('"tests_passed=$env:TESTS_PASSED" >> $env:GITHUB_OUTPUT'),
    'ci.yml should emit the hosted Windows Pester outcome through a stable output'
  );

  assertNoYamlValueMatches(
    windowsHostedJob,
    'reset-self-hosted-windows-runner.ps1',
    'ci.yml should not run persistent self-hosted cleanup against the ephemeral hosted runner'
  );
  assert.ok(
    !getSteps(windowsHostedJob).some(
      (step) =>
        step?.name === 'Prepare self-hosted Windows runner state' ||
        step?.name === 'Restore self-hosted Windows runner state'
    ),
    'ci.yml should not run persistent self-hosted state steps against the ephemeral hosted runner'
  );

  const reportContextStep = requireStep(
    windowsHostedJob,
    'Report hosted Windows context',
    'ci.yml should emit runner context for hosted Windows timing samples'
  );
  assert.ok(
    reportContextStep.run.includes('GITHUB_STEP_SUMMARY') &&
      reportContextStep.run.includes('RUNNER_NAME') &&
      reportContextStep.run.includes('RUNNER_ENVIRONMENT'),
    'ci.yml should emit runner context for hosted Windows timing samples'
  );

  assert.deepEqual(
    getJobNeeds(ciSuccessJob),
    [
      'detect-relevant-changes',
      'test-linux-dnsmasq',
      'test-windows-hosted',
      'test-rust',
      'test-delivery-contracts',
      'test-windows-virtualbox',
    ],
    'CI Success should require the hosted Windows Pester gate and not the self-hosted lane'
  );
  assertAnyStepRunIncludes(
    ciSuccessJob,
    'needs.test-windows-hosted.result',
    'CI Success should inspect needs.test-windows-hosted.result'
  );
  assertAnyStepRunIncludes(
    ciSuccessJob,
    'needs.test-windows-hosted.outputs.tests_passed',
    'CI Success should inspect needs.test-windows-hosted.outputs.tests_passed'
  );
  assertAnyStepRunIncludes(
    ciSuccessJob,
    'Hosted Windows Agent Tests (Pester)',
    'CI Success should report Hosted Windows Agent Tests (Pester)'
  );

  requireStep(
    windowsJob,
    'Prepare self-hosted Windows runner state',
    'windows-runner-pester.yml should reset persistent self-hosted Windows state before the Pester lane'
  );
  requireStep(
    windowsJob,
    'Restore self-hosted Windows runner state',
    'windows-runner-pester.yml should reset persistent self-hosted Windows state after the Pester lane'
  );
  assertAnyStepRunIncludes(
    windowsJob,
    'tests/e2e/ci/reset-self-hosted-windows-runner.ps1',
    'windows-runner-pester.yml should call reset-self-hosted-windows-runner.ps1'
  );

  // Source-text checks on PowerShell helpers (non-YAML)
  assert.ok(
    windowsRunnerReset.includes("Set-DnsClientServerAddress -InterfaceAlias 'Ethernet'") &&
      windowsRunnerReset.includes("@('1.1.1.1', '8.8.8.8')"),
    'the self-hosted Windows reset helper should restore external DNS so the runner can reconnect after client tests'
  );
  assert.ok(
    windowsRunnerReset.includes('Unregister-ScheduledTask') &&
      windowsRunnerReset.includes("'OpenPath-AgentUpdate'") &&
      windowsRunnerReset.includes("'OpenPath-Watchdog'"),
    'the self-hosted Windows reset helper should remove persistent OpenPath scheduled tasks between jobs'
  );
  const windowsDnsEngineHelper = readText('tests/e2e/ci/windows-dns-engine.ps1');
  assert.ok(
    windowsRunnerReset.includes('Remove-OpenPathE2EDnsEngineService') &&
      windowsDnsEngineHelper.includes('AcrylicDNSProxySvc') &&
      windowsRunnerReset.includes('Mozilla Firefox\\distribution'),
    'the self-hosted Windows reset helper should normalize Acrylic and Firefox policy state between jobs'
  );
  assert.ok(
    windowsRunnerReset.includes('takeown.exe') &&
      windowsRunnerReset.includes('icacls.exe') &&
      windowsRunnerReset.includes('/reset') &&
      windowsRunnerReset.includes('/T') &&
      windowsRunnerReset.includes('C:\\OpenPath'),
    'the self-hosted Windows reset helper should recover restrictive OpenPath ACLs before deleting the install root'
  );
  assert.ok(
    [windowsRunnerReset, windowsDnsEngineHelper].every(
      (script) =>
        !/sc\.exe\s+delete|Uninstall-Acrylic|Remove-OpenPathWindowsService/i.test(script) &&
        !script.includes('Acrylic DNS Proxy",')
    ) && !windowsRunnerReset.includes("Acrylic DNS Proxy'"),
    'the self-hosted Windows reset helper should preserve runner-provisioned Acrylic binaries and service for fast Windows lanes'
  );

  assertNoStepRunMatches(
    windowsJob,
    'git init .',
    'windows-runner-pester.yml should not keep the manual Windows checkout workaround'
  );
  assertNoStepRunMatches(
    windowsJob,
    'git fetch --no-tags --depth=1 origin',
    'windows-runner-pester.yml should not keep the manual Windows fetch workaround'
  );
  assertNoYamlValueMatches(
    ciWorkflow,
    'tests/e2e/ci/run-windows-unit-tests.ps1',
    'ci.yml should stop routing the Windows lane through the isolated CI helper'
  );
  assertNoYamlValueMatches(
    ciWorkflow,
    'manage-windows-job-processes.ps1',
    'ci.yml should stop routing the Windows lane through the old process cleanup helper'
  );
  assertNoYamlValueMatches(
    ciWorkflow,
    'tests/e2e/ci/report-windows-processes.ps1',
    'ci.yml should keep live Windows process diagnostics out of the required Pester lane'
  );
  assertNoYamlValueMatches(
    ciWorkflow,
    'tests\\e2e\\ci\\report-windows-processes.ps1',
    'ci.yml should keep live Windows process diagnostics out of the required Pester lane'
  );
  for (const forbiddenStepName of [
    'Capture Windows job process baseline',
    'Clean Windows orphaned shells',
    'Re-scan Windows processes after idle delay',
    'Inspect Windows success marker',
  ]) {
    assert.ok(
      !getAllSteps(ciWorkflow).some((step) => step?.name === forbiddenStepName),
      `ci.yml should not define step ${forbiddenStepName}`
    );
  }
  assert.ok(
    !getSteps(windowsJob).some((step) => step?.name === 'Report Windows process diagnostics'),
    'windows-runner-pester.yml should not re-run WMI process diagnostics immediately before runner orphan cleanup'
  );
  assert.ok(
    getJobEntries(ciWorkflow).some(
      ([, job]) => job?.outputs?.tests_passed === '${{ steps.job-status.outputs.tests_passed }}'
    ),
    'ci.yml should expose explicit tests_passed outputs for required CI lanes'
  );

  for (const step of getSteps(windowsJob)) {
    assert.notEqual(
      step?.shell,
      'bash',
      'windows-runner-pester.yml should avoid bash in the Windows lane'
    );
    assert.notEqual(
      step?.shell,
      'cmd',
      'windows-runner-pester.yml should not route the Windows lane through cmd'
    );
  }
  assert.ok(
    getSteps(windowsJob).some((step) => step?.shell === 'pwsh'),
    'windows-runner-pester.yml should use pwsh as the short-lived parent for the isolated Pester runner'
  );
  assertNoYamlValueMatches(
    windowsJob,
    'report-windows-processes.ps1',
    'windows-runner-pester.yml should not run live WMI process diagnostics in the required Windows lane'
  );

  // PowerShell helper source-text contracts
  assert.ok(
    windowsPesterRunner.includes('Set-StrictMode -Off'),
    'the isolated Pester child should preserve the legacy non-strict Pester runtime used by the required Windows suite'
  );
  assert.ok(
    windowsPesterRunner.includes('$aggregatorSuites = @('),
    'the isolated Pester runner should enumerate the Windows suite aggregators that must stay local-only'
  );
  assert.ok(
    windowsPesterRunner.includes("Get-ChildItem -Path 'windows/tests' -Filter '*.Tests.ps1' -File"),
    'the isolated Pester runner should discover the real Windows leaf suites from the suite directory'
  );
  assert.ok(
    windowsPesterRunner.includes('Where-Object { $_.Name -notin $aggregatorSuites }'),
    'the isolated Pester runner should exclude local-only Windows aggregator suites from the CI Pester path set'
  );
  assert.ok(
    windowsPesterShardPlan.includes("$script:HeavySuiteName = 'Windows.AppControl.Tests.ps1'") &&
      windowsPesterShardPlan.includes('$remainingSuitePaths') &&
      windowsPesterShardPlan.includes('$heavyPartitionTags') &&
      windowsPesterShardPlan.includes('$script:MeasuredSuiteWeightSeconds') &&
      windowsPesterShardPlan.includes('$script:MeasuredPartitionWeightSeconds') &&
      windowsPesterShardPlan.includes('Get-WindowsPesterLongestProcessingTimePlan') &&
      windowsPesterShardPlan.includes('AppControlShardA1') &&
      windowsPesterShardPlan.includes('AppControlShardB2') &&
      windowsPesterShardPlan.includes('needs at least'),
    'the Windows Pester shard plan should reserve the measured four-way AppControl split, keep measured weights for the hosted LPT plan, and fail closed below six shards'
  );
  assert.ok(
    windowsPesterRunner.includes('$units = @(Get-WindowsPesterRunUnits -Plan $plan)') &&
      windowsPesterRunner.includes('Get-WindowsPesterUnitTimeoutSeconds -Unit $unit') &&
      windowsPesterShardPlan.includes('foreach ($path in @($Plan.ExtraSuitePaths))') &&
      windowsPesterShardPlan.includes('$script:PartitionTimeoutFloorSeconds') &&
      windowsPesterRunner.includes('$unitTag = [string]$unit.Tag') &&
      windowsPesterRunner.includes("Add('-Tag'); [void]$startInfo.ArgumentList.Add($unitTag)"),
    'the isolated Pester runner should execute a tagged AppControl partition and the untagged extra suites of the same hosted shard'
  );
  assert.ok(
    windowsPesterRunner.includes('Import-Module (Join-Path $PSScriptRoot') &&
      windowsPesterRunner.includes('Get-WindowsPesterShardPlan'),
    'the isolated Pester runner should load the testable shard plan module'
  );
  assert.ok(
    windowsPesterRunner.includes('$config.Run.Path = @($SuiteFile)') &&
      windowsPesterRunner.includes('Get-WindowsPesterShardPlan'),
    'the isolated Pester runner should run the discovered leaf suite paths one file at a time'
  );
  assert.ok(
    windowsPesterRunner.includes(
      "throw 'Windows Pester suite discovery returned no leaf test files.'"
    ),
    'the isolated Pester runner should fail fast if Windows Pester suite discovery finds no executable leaf suites'
  );
  assert.ok(
    windowsPesterRunner.includes('[AllowEmptyCollection()][string[]]$SuiteXmlPaths') &&
      windowsPesterRunner.includes('file timed out ($leaf, ${effectiveTimeout}s)'),
    'the isolated Pester runner should report a file timeout as a file line instead of a parameter-binding error when no suite XML was produced'
  );
  assert.ok(
    windowsPesterRunner.includes('$config.Run.PassThru = $true'),
    'the isolated Pester runner should request a Pester result object so FailedCount reflects the real suite outcome'
  );
  assert.ok(
    windowsPesterRunner.includes('$config.TestResult.OutputPath = $ResultsPath'),
    'the isolated Pester runner should keep the Windows lane writing its NUnit XML result file'
  );
  assert.ok(
    windowsPesterRunner.includes('Invoke-Pester -Configuration $config'),
    'the isolated Pester runner should continue to execute the real Pester suite'
  );
  assert.ok(
    windowsPesterRunner.includes('function Receive-CompletedStream'),
    'the isolated Pester runner should use a bounded stream drain helper on timeout'
  );
  assert.ok(
    windowsPesterRunner.includes('$Task.Wait($TimeoutMilliseconds)'),
    'the isolated Pester runner should not block indefinitely waiting for stdout or stderr after timeout'
  );
  assert.ok(
    windowsPesterRunner.includes(
      "Receive-CompletedStream -Task $stdoutTask -StreamName 'STDOUT'"
    ) &&
      windowsPesterRunner.includes(
        "Receive-CompletedStream -Task $stderrTask -StreamName 'STDERR'"
      ),
    'the isolated Pester runner should bound normal stdout/stderr drains after child exit'
  );
  assert.ok(
    windowsPesterRunner.includes('KillIssued=$killedProcess'),
    'the isolated Pester runner should report whether the child process kill was issued on timeout'
  );
  assert.ok(
    windowsPesterRunner.includes(
      "throw 'Windows Pester suite did not produce windows-test-results.xml.'"
    ),
    'the isolated Pester runner should fail fast if the Windows lane does not emit its expected NUnit XML file'
  );
  assert.ok(
    windowsPesterRunner.includes("throw 'Invoke-Pester returned no result object.'"),
    'the isolated Pester runner should fail fast if Invoke-Pester does not return a result object'
  );
  assert.ok(
    windowsPesterRunner.includes(
      'throw "Windows Pester suite reported $($result.FailedCount) failure(s)."'
    ),
    'the isolated Pester runner should fail the Windows lane when the Pester result reports failures'
  );
  assert.ok(
    windowsPesterRunner.includes('Get-Job -ErrorAction SilentlyContinue'),
    'the isolated Pester runner should inspect lingering PowerShell jobs in the same test shell before exiting the Windows lane'
  );
  assert.ok(
    windowsPesterRunner.includes('Stop-Job -ErrorAction SilentlyContinue'),
    'the isolated Pester runner should stop lingering PowerShell jobs before exiting the Windows lane'
  );
  assert.ok(
    windowsPesterRunner.includes('Remove-Job -Force -ErrorAction SilentlyContinue'),
    'the isolated Pester runner should remove lingering PowerShell jobs before exiting the Windows lane'
  );
  assert.ok(
    windowsPesterRunner.includes("$null = $startInfo.Environment.Remove('RUNNER_TRACKING_ID')"),
    'the isolated Pester child should remove RUNNER_TRACKING_ID so Windows service helpers do not wedge Actions orphan cleanup'
  );
  assert.ok(
    windowsPesterRunner.includes('OPENPATH_WINDOWS_CI_ISOLATED_PESTER'),
    'the isolated Pester child should mark its execution mode for future diagnostics'
  );

  assert.ok(
    !Object.hasOwn(windowsJob, 'continue-on-error') &&
      !getSteps(windowsJob).some((step) => Object.hasOwn(step ?? {}, 'continue-on-error')),
    'a failed shard should turn the Windows Runner Pester run red: that run is the only verdict of the lane'
  );
  assert.ok(
    !getSteps(windowsJob).some(
      (step) =>
        step?.name === 'Hold successful Windows lane until timeout cancellation' ||
        step?.name === 'Write Windows success marker'
    ),
    'windows-runner-pester.yml should not use timeout-cancellation or success-marker workarounds'
  );
  assertNoStepRunMatches(
    windowsJob,
    'Start-Sleep -Seconds 3600',
    'windows-runner-pester.yml should not intentionally sleep the Windows lane until timeout'
  );
  assertNoStepRunMatches(
    windowsJob,
    'Set-Content -Path ci/windows-tests-passed.txt -Value success',
    'windows-runner-pester.yml should not materialize a Windows success marker file in the workspace'
  );
  assertNoStepRunMatches(
    windowsJob,
    'Out-File -FilePath $env:GITHUB_OUTPUT',
    'windows-runner-pester.yml should avoid the more error-prone multi-line Out-File pattern in the Windows lane outcome step'
  );

  assertAnyStepRunIncludes(
    ciSuccessJob,
    'tests passed, but the hosted Windows job ended as',
    'ci.yml should report runner teardown or timeout separately when Pester passed but the job result failed'
  );
  assertAnyStepRunIncludes(
    ciSuccessJob,
    '[[ "${{ needs.test-windows-hosted.result }}" == "success" ]] && \\',
    'ci.yml should require a normal successful Windows job result before accepting the Windows lane output'
  );
  assertNoStepRunMatches(
    ciWorkflow,
    '[[ "${{ needs.test-windows-hosted.result }}" == "cancelled" ]]',
    'ci.yml should not treat a cancelled Windows lane as a successful CI outcome'
  );
  // @source-text-contract: deliberate(yaml-comment-doc)
  assert.ok(
    readText('.github/workflows/ci.yml').includes(
      'CI Success is the canonical required signal for this workflow. Each lane'
    ),
    'ci.yml should document in the summary job why CI Success is the canonical required signal'
  );
  assertNoYamlValueMatches(
    ciWorkflow,
    'workflow run may finish with a global cancelled conclusion',
    'ci.yml should not document cancellation as an expected green path'
  );
  assertMainPushWithoutPathFilter(
    ciWorkflow,
    'ci.yml',
    'ci.yml should run on every main push, including release-please metadata changes'
  );

  const ciUploadSteps = getAllSteps(ciWorkflow).filter(
    (step) => step?.uses === 'actions/upload-artifact@v7'
  );
  const runnerPesterJob = getJob(runnerPesterWorkflow, 'test-windows', 'windows-runner-pester.yml');
  const runnerUploadSteps = getSteps(runnerPesterJob).filter(
    (step) => step?.uses === 'actions/upload-artifact@v7'
  );
  // The self-hosted Windows runners have no MSVC toolchain or Windows SDK: a hosted job
  // compiles the Rust native host once and the self-hosted shards only stage that executable.
  const runnerNativeHostJob = getJob(
    runnerPesterWorkflow,
    'build-rust-windows-native-host',
    'windows-runner-pester.yml'
  );
  assert.deepEqual(getRunsOn(runnerNativeHostJob), ['windows-2025']);
  const nativeHostUploadSteps = getSteps(runnerNativeHostJob).filter(
    (step) => step?.uses === 'actions/upload-artifact@v7'
  );
  assert.equal(nativeHostUploadSteps.length, 1, 'the hosted job uploads only the native host');
  assert.equal(nativeHostUploadSteps[0].with?.name, 'rust-windows-native-host-exe');
  assertUploadsBothRustExecutables(nativeHostUploadSteps[0]);
  assert.ok(getJobNeeds(runnerPesterJob).includes('build-rust-windows-native-host'));
  const runnerStageStep = getSteps(runnerPesterJob).find(
    (step) => step?.uses === './.github/actions/build-rust-windows'
  );
  assert.equal(
    runnerStageStep?.with?.['executable-artifact'],
    'rust-windows-native-host-exe',
    'self-hosted Pester shards must stage the hosted build instead of compiling'
  );
  assert.equal(
    ciUploadSteps.length,
    1,
    'ci.yml should upload only its Phase 5.3 progress artifact'
  );
  assert.equal(
    runnerUploadSteps.length,
    1,
    'windows-runner-pester.yml should upload only its Phase 5.3 progress artifact'
  );
  assert.equal(
    ciUploadSteps[0].with?.name,
    'windows-hosted-pester-progress-${{ matrix.shard }}',
    'ci.yml should upload the hosted Pester progress artifact'
  );
  assert.equal(
    runnerUploadSteps[0].with?.name,
    'windows-pester-progress-${{ matrix.shard }}',
    'windows-runner-pester.yml should upload the runner Pester progress artifact'
  );
  assert.ok(
    !getUsedActions(ciWorkflow).includes('actions/download-artifact@v4'),
    'ci.yml should avoid artifact downloads in the summary job'
  );
  assertNoYamlValueMatches(
    ciWorkflow,
    'windows_success_marker_restored',
    'ci.yml should not keep marker-restoration state for cancelled Windows lanes'
  );

  assert.ok(
    windowsProcessReporter.includes("ValidateSet('capture', 'report')"),
    'the Windows process reporter should remain available for manual investigation without being part of the required Windows lane'
  );
  assert.ok(
    windowsProcessReporter.includes('Get-CimInstance Win32_Process'),
    'the manual Windows process reporter should inspect the live Win32 process table when explicitly invoked'
  );
  for (const relativePath of [
    'windows/tests/Windows.Browser.ChromiumPolicy.Tests.ps1',
    'windows/tests/Windows.Browser.Diagnostics.Tests.ps1',
    'windows/tests/Windows.Browser.FirefoxPolicy.Tests.ps1',
    'windows/tests/Windows.Browser.NativeHost.Tests.ps1',
    'windows/tests/Windows.Browser.RequestReadiness.Tests.ps1',
  ]) {
    const browserTest = readText(relativePath);

    assert.ok(
      browserTest.includes('BeforeAll {'),
      `${relativePath} should continue to re-import its browser modules in BeforeAll`
    );
    assert.ok(
      browserTest.includes('Join-Path $PSScriptRoot "..\\lib"'),
      `${relativePath} should resolve browser module paths from PSScriptRoot inside the executable Pester scope`
    );
    assert.equal(
      browserTest.includes('Join-Path $PSScriptRoot ".." "lib"'),
      false,
      `${relativePath} should not use Join-Path with three parts, which fails in Windows PowerShell 5.1`
    );
  }
});

test('ci success fails closed when change detection fails or is cancelled', () => {
  const ciWorkflow = readWorkflow('.github/workflows/ci.yml');
  const ciSuccessJob = getJob(ciWorkflow, 'ci-success', 'ci.yml');
  const checkStep = requireStep(
    ciSuccessJob,
    'Check all jobs',
    'CI Success should define a Check all jobs step'
  );
  const script = String(checkStep.run ?? '');

  assert.ok(
    script.includes('needs.detect-relevant-changes.result'),
    'CI Success should inspect the change detection job result'
  );

  for (const result of ['failure', 'cancelled']) {
    assert.match(
      script,
      new RegExp(`\\$\\{\\{ needs\\.detect-relevant-changes\\.result \\}\\}" == "${result}"`),
      `CI Success should treat a ${result} change detection job as a failure`
    );
  }

  const changeDetectionCheckIndex = script.indexOf('needs.detect-relevant-changes.result');
  const linuxCheckIndex = script.indexOf('needs.test-linux-dnsmasq.result');
  const passedMessageIndex = script.indexOf('All CI checks passed');

  assert.ok(
    changeDetectionCheckIndex < linuxCheckIndex,
    'CI Success should report the change detection result before the test lane results'
  );
  assert.ok(
    changeDetectionCheckIndex < passedMessageIndex,
    'CI Success should check change detection before reporting all checks passed'
  );
});

test('installer contracts selects lanes through the lane selector', () => {
  const workflow = readWorkflow('.github/workflows/installer-contracts.yml');
  const detectJob = getJob(workflow, 'detect-relevant-changes', 'installer-contracts.yml');

  assert.equal(
    detectJob.permissions?.actions,
    'read',
    'installer lane selection should keep actions: read for the push diff base lookup'
  );
  assert.equal(
    detectJob.permissions?.contents,
    'read',
    'installer lane selection should keep contents: read for checkout'
  );
  assertAnyStepRunIncludes(
    detectJob,
    'node scripts/select-ci-lanes.mjs',
    'installer-contracts.yml should route changed paths through the lane selector'
  );
  assertAnyStepRunIncludes(
    detectJob,
    '--workflow installer-contracts',
    'installer-contracts.yml should pass --workflow installer-contracts'
  );
  assertAnyStepRunIncludes(
    detectJob,
    '--base-sha "$PUSH_DIFF_BASE_SHA"',
    'installer-contracts.yml should pass --base-sha "$PUSH_DIFF_BASE_SHA"'
  );
  assertAnyStepRunIncludes(
    detectJob,
    '--output "$GITHUB_OUTPUT"',
    'installer-contracts.yml should pass --output "$GITHUB_OUTPUT"'
  );

  const diffBaseStep = requireStep(
    detectJob,
    'Resolve push diff base',
    'installer-contracts.yml should resolve the push diff base from the last successful run'
  );
  assert.ok(
    diffBaseStep.run.includes('scripts/select-e2e-tests-diff-base.mjs') &&
      diffBaseStep.run.includes('--workflow installer-contracts.yml'),
    'installer-contracts.yml should resolve the push diff base from installer-contracts.yml history'
  );
  const filterStep = requireStep(
    detectJob,
    (step) => step?.id === 'filter',
    'installer-contracts.yml should define the filter step'
  );
  assert.equal(filterStep.env?.PUSH_DIFF_BASE_SHA, '${{ steps.diff-base.outputs.base_sha }}');
  assert.equal(filterStep.env?.PUSH_DIFF_BASE_REASON, '${{ steps.diff-base.outputs.base_reason }}');

  assertNoStepRunMatches(
    detectJob,
    'grep -Eq',
    'the installer detect job should not keep inline lane rules after moving to the selector'
  );
  assertNoYamlValueMatches(
    workflow,
    'github.event.before',
    'installer-contracts.yml must not fall back to the previous push SHA, which drops coverage after failed runs'
  );
});

test('documents hosted Windows Pester teardown history without repo-side cleanup hacks', () => {
  const agentInstructions = readText('AGENTS.md');
  const e2eReadme = readText('tests/e2e/README.md');
  const windowsPesterRunner = readText('tests/e2e/ci/run-windows-pester-isolated.ps1');

  assert.ok(
    agentInstructions.includes(
      'Do not reintroduce repo-side cleanup hacks for the historical hosted Windows Pester teardown cancellation.'
    ),
    'AGENTS.md should explicitly forbid repo-side cleanup hacks for the historical hosted Windows Pester teardown defect'
  );
  assert.match(
    agentInstructions,
    /Required Windows Pester coverage runs on GitHub-hosted `windows-2025`\. The same\s+shards also run on the pinned self-hosted OpenPath Windows runner/,
    'AGENTS.md should document the required hosted Pester gate and the non-blocking runner lane'
  );
  assert.ok(
    /Required Windows Pester coverage runs on GitHub-hosted `windows-2025`\. The same\s+shards also run on the pinned OpenPath self-hosted Windows runner/.test(
      e2eReadme
    ),
    'tests/e2e/README.md should document the required hosted Pester gate and the non-blocking runner lane'
  );
  assert.match(
    e2eReadme,
    /Destructive installer and\s+student-policy Windows lanes still target the pinned self-hosted runner\./,
    'tests/e2e/README.md should document that destructive Windows lanes stay self-hosted'
  );
  assert.ok(
    e2eReadme.includes(
      'Do not reintroduce descendant process cleanup, WMI process killing, success marker recovery, or timeout-sentinel logic without new upstream runner evidence and maintainer approval.'
    ),
    'tests/e2e/README.md should tell future agents not to reattempt repo-side hosted-runner cleanup fixes'
  );
  for (const forbiddenPattern of [
    'function Stop-DescendantProcesses',
    'Get-CimInstance Win32_Process',
    'Stop-Process -Id $candidate.ProcessId',
    'ParentProcessId -eq $ParentProcessId',
  ]) {
    assert.ok(
      !windowsPesterRunner.includes(forbiddenPattern),
      `the isolated Windows Pester runner should not reintroduce repo-side descendant cleanup: ${forbiddenPattern}`
    );
  }
});

test('CI cancels superseded runs of the same ref but isolates manual dispatches', () => {
  const ciWorkflow = readWorkflow('.github/workflows/ci.yml');

  assert.ok(
    ciWorkflow.concurrency && typeof ciWorkflow.concurrency === 'object',
    'ci.yml should declare a workflow-level concurrency group'
  );
  assert.equal(
    ciWorkflow.concurrency.group,
    "ci-${{ github.event_name == 'workflow_dispatch' && github.run_id || github.ref }}",
    'ci.yml should group pushes and pull requests by ref and give each manual dispatch its own group'
  );
  assert.equal(
    ciWorkflow.concurrency['cancel-in-progress'],
    true,
    'a newer push should free the self-hosted Windows runner from the superseded CI run'
  );
});

test('the self-hosted Windows Pester lane runs on every main push without holding the runner', () => {
  const workflow = readWorkflow('.github/workflows/windows-runner-pester.yml');
  const detectJob = getJob(workflow, 'detect-relevant-changes', 'windows-runner-pester.yml');
  const pesterJob = getJob(workflow, 'test-windows', 'windows-runner-pester.yml');

  assert.equal(workflow.name, 'Windows Runner Pester');
  assertMainPushWithoutPathFilter(
    workflow,
    'windows-runner-pester.yml',
    'change detection selects the lane, not on.push.paths'
  );
  assert.ok(hasTrigger(workflow, 'workflow_dispatch'), 'should support manual dispatch');
  assertNoTriggers(
    workflow,
    ['pull_request', 'pull_request_target'],
    'pull request code should not reach the persistent runner through this lane'
  );
  assert.equal(
    workflow.concurrency?.group,
    "windows-runner-pester-${{ github.event_name == 'workflow_dispatch' && github.run_id || github.ref }}",
    'a newer push should supersede the previous run and manual dispatches should be isolated'
  );
  assert.equal(workflow.concurrency?.['cancel-in-progress'], true);
  assertAnyStepRunIncludes(
    detectJob,
    '--workflow windows-runner-pester.yml',
    'the diff base should be the last successful run of this workflow, so a cancelled or red run stays covered'
  );
  assertAnyStepRunIncludes(
    detectJob,
    'node scripts/select-ci-lanes.mjs',
    'the lane should reuse the lane selector'
  );
  assertAnyStepRunIncludes(
    detectJob,
    '--workflow ci',
    'the lane should reuse the windows_bound rules that ci.yml uses'
  );
  assert.equal(
    detectJob.outputs?.windows_bound,
    '${{ steps.filter.outputs.windows_bound }}',
    'the lane should expose windows_bound output'
  );
  assert.equal(
    pesterJob.strategy?.['fail-fast'],
    false,
    'pester strategy should set fail-fast: false'
  );
  assert.equal(
    pesterJob.strategy?.['max-parallel'],
    2,
    'at most two shards may queue so the E2E jobs can take a runner between shards'
  );
  assert.equal(
    pesterJob.name,
    'Windows Agent Tests (Pester, shard ${{ matrix.shard }}/6)',
    'publish-windows-canary.yml finds the runner shards by this job name'
  );
});

test('every self-hosted Windows workflow job that resets the runner holds the shared runner lock', () => {
  const workflowsDir = resolve(projectRoot, '.github/workflows');
  const workflowFiles = readdirSync(workflowsDir)
    .filter((name) => name.endsWith('.yml') || name.endsWith('.yaml'))
    .sort();
  const checkedJobs = [];

  for (const fileName of workflowFiles) {
    const workflow = readWorkflow(`.github/workflows/${fileName}`);

    for (const [jobId, job] of getJobEntries(workflow)) {
      const steps = getSteps(job);
      const resetsRunner = steps.some(
        (step) =>
          typeof step?.run === 'string' &&
          step.run.includes('tests/e2e/ci/reset-self-hosted-windows-runner.ps1')
      );
      if (!resetsRunner) {
        continue;
      }
      checkedJobs.push(`${fileName}:${jobId}`);

      const acquireStep = requireStep(
        job,
        'Acquire shared Windows runner lock',
        `${fileName}:${jobId} must acquire the shared Windows runner lock`
      );
      assert.equal(
        acquireStep.id,
        'acquire-runner-lock',
        `${fileName}:${jobId} must tag the lock acquisition step with id: acquire-runner-lock`
      );
      assert.ok(
        String(acquireStep.run ?? '').includes(
          'tests/e2e/ci/acquire-shared-windows-runner-lock.ps1'
        ),
        `${fileName}:${jobId} must call acquire-shared-windows-runner-lock.ps1`
      );

      assertStepOrder(
        job,
        'Acquire shared Windows runner lock',
        'Prepare self-hosted Windows runner state',
        `${fileName}:${jobId} must acquire the shared Windows runner lock before resetting the runner`
      );

      const restoreStep = requireStep(
        job,
        'Restore self-hosted Windows runner state',
        `${fileName}:${jobId} must restore self-hosted Windows runner state`
      );
      assert.equal(
        restoreStep.if,
        "always() && steps.acquire-runner-lock.outcome == 'success'",
        `${fileName}:${jobId} must only run the teardown reset if it actually acquired the shared runner lock`
      );

      const releaseStep = requireStep(
        job,
        'Release shared Windows runner lock',
        `${fileName}:${jobId} must release the shared Windows runner lock`
      );
      assert.equal(
        releaseStep.if,
        'always()',
        `${fileName}:${jobId} must always attempt to release its own shared runner lock`
      );
      assert.ok(
        String(releaseStep.run ?? '').includes(
          'tests/e2e/ci/release-shared-windows-runner-lock.ps1'
        ),
        `${fileName}:${jobId} must call release-shared-windows-runner-lock.ps1`
      );

      assertStepOrder(
        job,
        'Restore self-hosted Windows runner state',
        'Release shared Windows runner lock',
        `${fileName}:${jobId} must release the shared Windows runner lock after restoring runner state`
      );
    }
  }

  assert.ok(
    checkedJobs.includes('windows-runner-pester.yml:test-windows'),
    'expected windows-runner-pester.yml:test-windows to be guarded by the shared Windows runner lock contract'
  );
  assert.ok(
    checkedJobs.includes('e2e-tests.yml:windows-e2e') &&
      checkedJobs.includes('e2e-tests.yml:windows-captive-portal-navigation'),
    'expected e2e-tests.yml Windows jobs to be guarded by the shared Windows runner lock contract'
  );
});

test('hosted Windows CI checks the openpathd executable that the build action staged', () => {
  const job = getJob(readWorkflow('.github/workflows/ci.yml'), 'test-windows-hosted', 'ci.yml');
  const step = requireStep(
    job,
    (candidate) => candidate?.name === 'Verify openpathd on Windows',
    'ci.yml should verify openpathd on a real Windows'
  );
  assert.match(step.run, /-BinaryPath windows\/agent\/prebuilt\/openpathd\.exe/u);
  assert.doesNotMatch(step.run, /cargo/u, 'a second build would test a binary that never ships');
  assert.equal(step.if, 'matrix.shard == 1');
});

test('CI meets the real VirtualBox: pinned in CI Success, latest release weekly outside it', () => {
  const scriptPath = 'tests/e2e/ci/test-windows-virtualbox-bridge.ps1';
  const scriptName = 'test-windows-virtualbox-bridge.ps1';
  const ciWorkflow = readWorkflow('.github/workflows/ci.yml');
  const job = getJob(ciWorkflow, 'test-windows-virtualbox', 'ci.yml');
  const ciSuccessJob = getJob(ciWorkflow, 'ci-success', 'ci.yml');
  const weekly = readWorkflow('.github/workflows/virtualbox-latest.yml');
  const weeklyJob = getJob(weekly, 'latest-virtualbox', 'virtualbox-latest.yml');

  assert.ok(existsSync(resolve(projectRoot, scriptPath)));
  assert.equal(job.if, "needs.detect-relevant-changes.outputs.virtualbox_bound == 'true'");
  assert.deepEqual(getRunsOn(job), ['windows-2025']);
  assert.deepEqual(getRunsOn(weeklyJob), ['windows-2025']);
  assert.ok(job['timeout-minutes'] > 0 && weeklyJob['timeout-minutes'] > 0);
  assert.ok(
    readText(scriptPath).includes(`$PinnedSha256 = '${job.env.VIRTUALBOX_SHA256}'`),
    'ci.yml should cache the installer under the hash the script pins'
  );
  assertAnyStepRunIncludes(job, scriptName, 'ci.yml should run the VirtualBox script');
  assertAnyStepRunIncludes(ciSuccessJob, 'needs.test-windows-virtualbox.outputs.tests_passed');
  assert.match(
    readText(scriptPath),
    /try \{ Assert-ProductCutsVmInternet \}/,
    'the VirtualBox script should also cut and allow Internet and USB of virtual machines'
  );

  assertAnyStepRunIncludes(weeklyJob, `${scriptName} -Latest`, 'weekly run uses the latest');
  assert.ok(hasTrigger(weekly, 'schedule') && hasTrigger(weekly, 'workflow_dispatch'));
  assert.ok(!hasTrigger(weekly, 'push'), 'a new VirtualBox release must not block a push');
  assert.equal(weekly.on.workflow_dispatch.inputs.version.default, 'latest');
  assertNoStepRunMatches(weeklyJob, 'inputs.', 'inputs reach the script through env');
});
