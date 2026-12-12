// This test reads and asserts over the source text of workflow files.
// Guarded files: .github/workflows/ci.yml, .github/workflows/e2e-tests.yml, and many others listed in docs/contract-tests.md.
// Before renaming jobs, steps, script paths, or env keys in those files, update the matching assertions here.
import assert from 'node:assert/strict';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, test } from 'node:test';
import { RELEASE_INPUT_DEFINITIONS } from '../../scripts/openpath-release-inputs.mjs';
import { extractWorkflowJobBlock, projectRoot, readText } from './support.mjs';

function extractWorkflowPushTrigger(workflowText) {
  const match = workflowText.match(/^on:\n {2}push:\n([\s\S]*?)(?=^ {2}[a-z0-9_-]+:\n|^\S)/m);
  assert.ok(match, 'workflow should declare an on.push trigger');
  return match[1];
}

function assertMainPushWithoutPathFilter(workflowText, workflowFile, message) {
  const pushTrigger = extractWorkflowPushTrigger(workflowText);

  assert.match(pushTrigger, /branches: \[main\]/, `${workflowFile} should push on main`);
  assert.ok(!pushTrigger.includes('paths:'), message);
}

describe('repository verification contract', () => {
  test('workflow helpers pin Node 24 compatible GitHub Action majors', () => {
    const cases = [
      {
        relativePath: '.github/workflows/ci.yml',
        required: ['actions/checkout@v6'],
        forbidden: ['actions/checkout@v4'],
      },
      {
        relativePath: '.github/workflows/verify-trailers.yml',
        required: ['actions/checkout@v6'],
        forbidden: ['actions/checkout@v4'],
      },
      {
        relativePath: '.github/workflows/security.yml',
        required: [
          'actions/setup-node@v6',
          'aquasecurity/trivy-action@v0.35.0',
          'github/codeql-action/init@v4',
          'github/codeql-action/analyze@v4',
          'github/codeql-action/upload-sarif@v4',
          "GITLEAKS_VERSION: '8.30.1'",
          'gitleaks dir . --redact --no-banner --no-color --verbose',
          'npm audit --audit-level=high --json > audit-report.json || true',
          'node scripts/check-npm-audit-critical.mjs audit-report.json',
        ],
        forbidden: [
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
        required: ['actions/checkout@v6', 'softprops/action-gh-release@v3'],
        forbidden: ['actions/checkout@v4', 'softprops/action-gh-release@v2'],
      },
      {
        relativePath: '.github/workflows/release-extension.yml',
        required: ['actions/checkout@v6', 'softprops/action-gh-release@v3'],
        forbidden: ['actions/checkout@v4', 'softprops/action-gh-release@v2'],
      },
      {
        relativePath: '.github/workflows/build-deb.yml',
        required: ['actions/checkout@v6', 'softprops/action-gh-release@v3'],
        forbidden: ['actions/checkout@v4', 'softprops/action-gh-release@v2'],
      },
      {
        relativePath: '.github/workflows/firefox-release-assets.yml',
        required: ['actions/checkout@v6', 'actions/upload-artifact@v7'],
        forbidden: ['actions/checkout@v4', 'actions/upload-artifact@v4'],
      },
      {
        relativePath: '.github/actions/setup-node/action.yml',
        required: ['actions/setup-node@v6'],
        forbidden: ['actions/setup-node@v4'],
      },
      {
        relativePath: '.github/workflows/reusable-docker.yml',
        required: ['docker/login-action@v4'],
        forbidden: ['FORCE_JAVASCRIPT_ACTIONS_TO_NODE24', 'docker/login-action@v3'],
      },
      {
        relativePath: '.github/actions/docker-build/action.yml',
        required: ['docker/setup-buildx-action@v4', 'docker/build-push-action@v7'],
        forbidden: ['docker/setup-buildx-action@v3', 'docker/build-push-action@v6'],
      },
    ];

    for (const { relativePath, required, forbidden } of cases) {
      const content = readText(relativePath);

      for (const version of required) {
        assert.ok(content.includes(version), `${relativePath} should include ${version}`);
      }

      for (const version of forbidden) {
        assert.ok(!content.includes(version), `${relativePath} should not include ${version}`);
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
    const workflow = readText(relativePath);

    assert.ok(workflow.includes('branches: [main]'), `${relativePath} should target main`);
    assert.ok(
      !workflow.includes('branches: [main, master]'),
      `${relativePath} should not target master`
    );
  }
});

test('Windows browser-boundary probes run under Windows PowerShell', () => {
  for (const relativePath of [
    '.github/workflows/e2e-tests.yml',
    '.github/workflows/e2e-hosted-pilot.yml',
  ]) {
    const workflow = readText(relativePath);
    const marker = '- name: Run Windows browser boundary probes';
    const markerIndex = workflow.indexOf(marker);
    const nextStepIndex = workflow.indexOf('\n      - name:', markerIndex + marker.length);
    const step =
      markerIndex >= 0
        ? workflow.slice(markerIndex, nextStepIndex >= 0 ? nextStepIndex : workflow.length)
        : '';

    assert.ok(step, `${relativePath} should define the browser-boundary step`);
    assert.match(
      step,
      /powershell\.exe -NoProfile -ExecutionPolicy Bypass -File tests\/e2e\/ci\/run-windows-browser-boundary-ci\.ps1/,
      `${relativePath} should invoke the boundary harness with Windows PowerShell`
    );
    assert.doesNotMatch(
      step,
      /pwsh -NoProfile -ExecutionPolicy Bypass -File tests\/e2e\/ci\/run-windows-browser-boundary-ci\.ps1/,
      `${relativePath} should not invoke the AppLocker boundary harness through PowerShell 7`
    );
  }
});

test('verify trailers workflow exempts dependency and release bots while enforcing human pushes', () => {
  const workflow = readText('.github/workflows/verify-trailers.yml');

  for (const required of [
    'pull_request:',
    'push:',
    'branches: [main]',
    'EVENT_NAME: ${{ github.event_name }}',
    'ACTOR: ${{ github.actor }}',
    'BEFORE_SHA: ${{ github.event.before }}',
    'AFTER_SHA: ${{ github.sha }}',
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
    assert.ok(workflow.includes(required), `verify-trailers.yml should include ${required}`);
  }

  assert.ok(
    workflow.includes('git rev-list --no-merges "$BEFORE_SHA..$AFTER_SHA"'),
    'verify-trailers.yml should validate push ranges on main'
  );
  assert.ok(
    workflow.includes('git rev-list --no-merges "$base_ref"..HEAD'),
    'verify-trailers.yml should validate pull request ranges against the base branch'
  );
});

test('prerelease deb publish keys off the CI Success summary job instead of the workflow conclusion', () => {
  const prereleaseWorkflow = readText('.github/workflows/prerelease-deb.yml');

  assert.ok(
    prereleaseWorkflow.includes('Inspect CI Success summary job'),
    'prerelease-deb.yml should inspect the CI Success summary job before building prerelease artifacts'
  );
  assert.ok(
    prereleaseWorkflow.includes('actions/runs/${{ github.event.workflow_run.id }}/jobs'),
    'prerelease-deb.yml should query the triggering CI workflow jobs so it can recover the canonical CI Success result'
  );
  assert.ok(
    prereleaseWorkflow.includes('select(.name == "CI Success")'),
    'prerelease-deb.yml should key prerelease publishing off the CI Success summary job'
  );
  assert.ok(
    prereleaseWorkflow.includes('ci_success_conclusion'),
    'prerelease-deb.yml should expose the recovered CI Success job conclusion as an output'
  );
  assert.ok(
    prereleaseWorkflow.includes("needs.ci-success.outputs.ci_success_conclusion == 'success'"),
    'prerelease-deb.yml should allow prerelease publishing when the CI Success summary job passed'
  );
  assert.ok(
    !prereleaseWorkflow.includes("github.event.workflow_run.conclusion == 'success'"),
    'prerelease-deb.yml should depend on the canonical CI Success summary rather than a broad workflow conclusion'
  );
});

test('prerelease deb supports generic workflow dispatch from the dispatched ref', () => {
  const prereleaseWorkflow = readText('.github/workflows/prerelease-deb.yml');
  const ciSuccessBlock = extractWorkflowJobBlock(prereleaseWorkflow, 'ci-success');
  const buildBlock = extractWorkflowJobBlock(prereleaseWorkflow, 'build-prerelease');
  const releaseGateBlock = extractWorkflowJobBlock(prereleaseWorkflow, 'release-quality-gate');

  assert.match(
    prereleaseWorkflow,
    /on:\s*\n(?:[\s\S]*?)workflow_dispatch:\s*\n(?:[\s\S]*?)workflow_run:/,
    'prerelease-deb.yml should allow generic manual dispatch while preserving workflow_run triggering'
  );
  assert.ok(
    prereleaseWorkflow.includes('prerelease_sha:'),
    'prerelease-deb.yml should expose one resolved prerelease SHA for all downstream jobs'
  );
  assert.ok(
    ciSuccessBlock.includes('echo "prerelease_sha=${{ github.sha }}"'),
    'workflow_dispatch prerelease runs should resolve the dispatched ref SHA from github.sha'
  );
  assert.ok(
    ciSuccessBlock.includes('echo "prerelease_sha=${{ github.event.workflow_run.head_sha }}"'),
    'workflow_run prerelease runs should keep using the triggering CI workflow head SHA'
  );
  assert.ok(
    buildBlock.includes('ref: ${{ needs.ci-success.outputs.prerelease_sha }}'),
    'prerelease build should checkout the resolved prerelease SHA'
  );
  assert.ok(
    releaseGateBlock.includes('--sha "${{ needs.ci-success.outputs.prerelease_sha }}"'),
    'prerelease release gate should require evidence for the resolved prerelease SHA'
  );
});

test('Debian package workflows block package creation behind the Release Quality Gate', () => {
  const buildDebWorkflow = readText('.github/workflows/build-deb.yml');
  const prereleaseWorkflow = readText('.github/workflows/prerelease-deb.yml');

  for (const [name, workflow] of [
    ['build-deb.yml', buildDebWorkflow],
    ['prerelease-deb.yml', prereleaseWorkflow],
  ]) {
    const releaseGateBlock = extractWorkflowJobBlock(workflow, 'release-quality-gate');
    const packageJobBlock =
      name === 'build-deb.yml'
        ? extractWorkflowJobBlock(workflow, 'build')
        : extractWorkflowJobBlock(workflow, 'build-prerelease');

    assert.ok(
      releaseGateBlock.includes('name: Release Quality Gate'),
      `${name} should concentrate missing E2E/installer evidence in a Release Quality Gate job`
    );
    assert.ok(
      releaseGateBlock.includes('scripts/require-release-quality-gate.mjs'),
      `${name} should use the shared release quality gate helper`
    );
    assert.ok(
      releaseGateBlock.includes('--require "E2E Tests::E2E Summary"') &&
        releaseGateBlock.includes('--require "Installer Contracts::Installer Contracts Success"'),
      `${name} should require green E2E and installer evidence before package jobs run`
    );
    assert.ok(
      packageJobBlock.includes('needs: release-quality-gate') ||
        packageJobBlock.includes('needs: [ci-success, release-quality-gate]'),
      `${name} package creation should wait for Release Quality Gate`
    );
  }
});

test('Firefox release signing workflows are resilient to AMO throttling and reruns', () => {
  const buildDebWorkflow = readText('.github/workflows/build-deb.yml');
  const prereleaseWorkflow = readText('.github/workflows/prerelease-deb.yml');
  const firefoxAssetsWorkflow = readText('.github/workflows/firefox-release-assets.yml');
  const prepareAction = readText('.github/actions/prepare-firefox-release-artifacts/action.yml');
  const buildPrereleaseDebAction = readText('.github/actions/build-prerelease-deb/action.yml');

  assert.ok(
    prereleaseWorkflow.includes('concurrency:'),
    'prerelease-deb.yml should cancel obsolete prerelease signing waits instead of queueing them'
  );
  assert.ok(
    prereleaseWorkflow.includes('cancel-in-progress: true'),
    'prerelease-deb.yml should keep only the newest prerelease run active for the branch'
  );

  for (const [name, workflow] of [
    ['build-deb.yml', buildDebWorkflow],
    ['prerelease-deb.yml', prereleaseWorkflow],
  ]) {
    assert.ok(
      !workflow.includes('amo-version: 2.0.${{ github.run_number }}.${{ github.run_attempt }}'),
      `${name} should let the Firefox release action derive stable AMO versions from the payload hash`
    );
    assert.ok(
      !workflow.includes('2.0.${{ github.run_number }}"'),
      `${name} should not reuse the same AMO version across reruns`
    );
    assert.ok(
      !workflow.includes('npm run sign:firefox-release'),
      `${name} should not call AMO signing directly from the Debian workflow`
    );
  }

  assert.ok(
    buildDebWorkflow.includes('uses: ./.github/actions/prepare-firefox-release-artifacts'),
    'build-deb.yml should prepare Firefox release artifacts through the cache-aware action'
  );
  assert.ok(
    prereleaseWorkflow.includes('uses: ./.github/actions/build-prerelease-deb'),
    'prerelease-deb.yml should build the prerelease package through the shared composite action'
  );
  assert.ok(
    buildPrereleaseDebAction.includes('uses: ./.github/actions/prepare-firefox-release-artifacts'),
    'build-prerelease-deb should prepare Firefox release artifacts through the cache-aware action'
  );
  assert.ok(
    buildDebWorkflow.includes("OPENPATH_REQUIRE_FIREFOX_RELEASE_ARTIFACTS: '1'"),
    'stable Debian publishing should still require signed Firefox release artifacts in the Debian package'
  );
  assert.ok(
    !prereleaseWorkflow.includes("OPENPATH_REQUIRE_FIREFOX_RELEASE_ARTIFACTS: '1'"),
    'prerelease publishing should not block unstable Linux packages on AMO approval'
  );
  assert.ok(
    buildPrereleaseDebAction.includes("sign-on-cache-miss: 'false'"),
    'prerelease publishing should reuse cached signed Firefox assets but avoid new AMO signing waits'
  );
  assert.ok(
    buildPrereleaseDebAction.includes("require-signed-artifacts: 'false'"),
    'prerelease publishing should allow fallback browser assets while runtime health rejects disabled Firefox extensions'
  );

  assert.ok(
    prepareAction.includes('firefox-release-payload-hash.mjs'),
    'cache-aware Firefox release action should key reuse by the release payload hash'
  );
  assert.ok(
    prepareAction.indexOf('firefox-release-payload-hash.mjs') <
      prepareAction.indexOf('firefox-release-amo-version.mjs'),
    'cache-aware Firefox release action should derive the AMO version after computing the payload hash'
  );
  assert.ok(
    prepareAction.includes('required: false') &&
      prepareAction.includes('firefox-release-amo-version.mjs'),
    'cache-aware Firefox release action should make amo-version an optional override and derive it otherwise'
  );
  assert.ok(
    prepareAction.includes('actions/cache/restore@v5'),
    'cache-aware Firefox release action should restore previously signed release artifacts with the current cache restore major'
  );
  assert.ok(
    prepareAction.includes('actions/cache/save@v5'),
    'cache-aware Firefox release action should save newly signed release artifacts with the current cache save major'
  );
  assert.ok(
    !prepareAction.includes('actions/cache/restore@v4') &&
      !prepareAction.includes('actions/cache/save@v4'),
    'cache-aware Firefox release action should not use the previous cache action major'
  );
  assert.ok(
    prepareAction.includes('verify-firefox-release-artifacts.mjs'),
    'cache-aware Firefox release action should verify restored and newly signed artifacts'
  );
  assert.ok(
    prepareAction.includes('npm run sign:firefox-release'),
    'cache-aware Firefox release action should still sign through AMO when the cache misses'
  );
  assert.ok(
    prepareAction.includes('npm run build:firefox-source') &&
      prepareAction.includes('npm run verify:amo-submission') &&
      prepareAction.includes('WEB_EXT_SIGN_SOURCE_CODE_ARCHIVE') &&
      prepareAction.includes('WEB_EXT_AMO_METADATA'),
    'cache-aware Firefox release action should attach source and reviewer metadata to AMO submissions'
  );
  assert.ok(
    prepareAction.includes('approval-timeout-seconds:'),
    'cache-aware Firefox release action should expose an approval timeout input'
  );
  assert.ok(
    prepareAction.includes('total-timeout-seconds:'),
    'cache-aware Firefox release action should expose a total signing timeout input'
  );
  assert.ok(
    prepareAction.includes('process-timeout-buffer-seconds:'),
    'cache-aware Firefox release action should expose a web-ext process timeout buffer input'
  );
  assert.ok(
    prepareAction.includes('sign-on-cache-miss:') && prepareAction.includes("default: 'true'"),
    'cache-aware Firefox release action should default to signing on cache miss for stable release safety'
  );
  assert.ok(
    prepareAction.includes('require-signed-artifacts:') &&
      prepareAction.includes("default: 'true'"),
    'cache-aware Firefox release action should default to requiring signed artifacts for stable release safety'
  );
  assert.ok(
    prepareAction.includes('artifact-source:') &&
      prepareAction.includes('signed-artifacts-present:') &&
      prepareAction.includes('release-state:'),
    'cache-aware Firefox release action should report whether artifacts came from cache, signing, or were skipped'
  );
  assert.ok(
    prepareAction.includes('id: sign-firefox-release') &&
      prepareAction.includes('continue-on-error: true') &&
      prepareAction.includes('steps.sign-firefox-release.outcome'),
    'cache-aware Firefox release action should inspect failed AMO signing before applying the release gate'
  );
  for (const state of [
    'cache-hit',
    'fresh-signing',
    'manual-review-required',
    'timeout',
    'hard-failure',
  ]) {
    assert.ok(
      prepareAction.includes(state),
      `cache-aware Firefox release action should surface ${state} as an explicit release state`
    );
  }
  assert.ok(
    prepareAction.includes('amo-signing-state.json') &&
      prepareAction.includes('fileStatus=unreviewed') &&
      prepareAction.includes('Manual AMO review required'),
    'cache-aware Firefox release action should turn repeated AMO unreviewed status into a manual-review-required action error'
  );
  assert.ok(
    prepareAction.includes('Skipping AMO signing') &&
      prepareAction.includes('require-signed-artifacts'),
    'cache-aware Firefox release action should have an explicit non-blocking cache-miss path and a strict guard'
  );
  assert.ok(
    prepareAction.includes("default: '1800'"),
    'cache-aware Firefox release action should bound total AMO signing time to 30 minutes by default'
  );
  assert.ok(
    prepareAction.includes("default: '1200'"),
    'cache-aware Firefox release action should leave 10 minutes of the 30-minute budget for AMO recovery'
  );
  assert.ok(
    prepareAction.includes("default: '120'"),
    'cache-aware Firefox release action should keep a bounded web-ext parent-process buffer'
  );
  assert.ok(
    prepareAction.includes("default: '2700'"),
    'cache-aware Firefox release action should keep the long throttle wait as the stable default'
  );
  assert.ok(
    prepareAction.includes("default: '2'"),
    'cache-aware Firefox release action should keep two AMO retries as the stable default'
  );
  assert.ok(
    prepareAction.includes("default: '30'"),
    'cache-aware Firefox release action should keep the retry buffer as the stable default'
  );
  assert.ok(
    buildPrereleaseDebAction.includes('steps.firefox-release.outputs.artifact-source'),
    'prerelease publishing should summarize whether signed Firefox assets were cached or skipped'
  );
  assert.ok(
    firefoxAssetsWorkflow.includes("workflows: ['CI']") &&
      firefoxAssetsWorkflow.includes('workflow_dispatch:'),
    'Firefox release assets should be seeded after main CI and allow manual reseeding'
  );
  assert.ok(
    firefoxAssetsWorkflow.includes('select(.name == "CI Success")') &&
      firefoxAssetsWorkflow.includes("ci_success_conclusion == 'success'"),
    'Firefox release asset seeding should wait for the canonical CI Success job'
  );
  assert.ok(
    firefoxAssetsWorkflow.includes('uses: ./.github/actions/prepare-firefox-release-artifacts'),
    'Firefox release asset seeding should reuse the cache-aware signing action'
  );
  assert.ok(
    firefoxAssetsWorkflow.includes('amo-version:') &&
      firefoxAssetsWorkflow.includes('needs.resolve-source.outputs.amo_version') &&
      firefoxAssetsWorkflow.includes('github.event.inputs.amo-version'),
    'Firefox release asset seeding should allow manual AMO version override for stuck AMO recoveries'
  );
  assert.ok(
    !firefoxAssetsWorkflow.includes(
      'amo-version: 2.0.${{ github.run_number }}.${{ github.run_attempt }}'
    ),
    'Firefox release asset seeding should use payload-stable AMO versions instead of creating a new version per run'
  );
  assert.ok(
    firefoxAssetsWorkflow.includes('firefox-extension/payload-hash.txt') &&
      firefoxAssetsWorkflow.includes('firefox-extension/dist/**') &&
      firefoxAssetsWorkflow.includes('firefox-extension/build/firefox-release/**') &&
      firefoxAssetsWorkflow.includes(
        'openpath-firefox-release-assets-${{ steps.firefox-release.outputs.payload-hash }}'
      ),
    'Firefox release asset seeding should publish reusable payload-hash artifacts with dist and signed release files'
  );
  assert.ok(
    !firefoxAssetsWorkflow.includes('--fallback-repo') &&
      !firefoxAssetsWorkflow.includes('source_repo'),
    'OpenPath Firefox release asset seeding must stay generic and avoid downstream wrapper fallback logic'
  );
  assert.ok(
    !buildDebWorkflow.includes('approval-timeout-seconds: 0'),
    'stable Debian publishing should not disable the web-ext approval timeout'
  );
  assert.ok(
    prepareAction.includes(
      'WEB_EXT_SIGN_MAX_THROTTLE_WAIT_SECONDS: ${{ inputs.max-throttle-wait-seconds }}'
    ),
    'cache-aware Firefox release action should wire the throttle wait input into signing'
  );
  assert.ok(
    prepareAction.includes('WEB_EXT_SIGN_RETRY_BUFFER_SECONDS: ${{ inputs.retry-buffer-seconds }}'),
    'cache-aware Firefox release action should wire the retry buffer input into signing'
  );
  assert.ok(
    prepareAction.includes('WEB_EXT_SIGN_MAX_RETRIES: ${{ inputs.max-retries }}'),
    'cache-aware Firefox release action should wire the retry count input into signing'
  );
  assert.ok(
    prepareAction.includes(
      'WEB_EXT_SIGN_APPROVAL_TIMEOUT_SECONDS: ${{ inputs.approval-timeout-seconds }}'
    ),
    'cache-aware Firefox release action should wire the approval timeout input into signing'
  );
  assert.ok(
    prepareAction.includes(
      'WEB_EXT_SIGN_TOTAL_TIMEOUT_SECONDS: ${{ inputs.total-timeout-seconds }}'
    ),
    'cache-aware Firefox release action should wire the total timeout input into signing'
  );
  assert.ok(
    prepareAction.includes(
      'WEB_EXT_SIGN_PROCESS_TIMEOUT_BUFFER_SECONDS: ${{ inputs.process-timeout-buffer-seconds }}'
    ),
    'cache-aware Firefox release action should wire the process timeout buffer input into signing'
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

test('self-hosted Linux runner smoke workflow is manual and pinned to the OpenPath runner', () => {
  const smokeWorkflow = readText('.github/workflows/self-hosted-linux-runner-smoke.yml');

  assert.ok(
    smokeWorkflow.includes('workflow_dispatch:'),
    'self-hosted runner smoke must only be manually dispatched'
  );
  assert.ok(
    !smokeWorkflow.includes('pull_request:') && !smokeWorkflow.includes('push:'),
    'self-hosted runner smoke must not run on untrusted or automatic repository events'
  );
  assert.ok(
    smokeWorkflow.includes('runs-on: [self-hosted, Linux, X64, proxmox, openpath]'),
    'self-hosted runner smoke should target only the OpenPath Linux runner labels'
  );
  assert.ok(
    smokeWorkflow.includes('openpath-linux-102'),
    'self-hosted runner smoke should verify the expected OpenPath runner name'
  );
  assert.ok(
    smokeWorkflow.includes('actions/checkout@v6') &&
      smokeWorkflow.includes('persist-credentials: false'),
    'self-hosted runner smoke should use checkout without persisted credentials'
  );
});

test('self-hosted Windows runner smoke workflow is manual and pinned to the OpenPath runner', () => {
  const smokeWorkflow = readText('.github/workflows/self-hosted-windows-runner-smoke.yml');

  assert.ok(
    smokeWorkflow.includes('workflow_dispatch:'),
    'self-hosted Windows runner smoke must only be manually dispatched'
  );
  assert.ok(
    !smokeWorkflow.includes('pull_request:') && !smokeWorkflow.includes('push:'),
    'self-hosted Windows runner smoke must not run on untrusted or automatic repository events'
  );
  assert.ok(
    smokeWorkflow.includes('runs-on: [self-hosted, Windows, X64, proxmox, openpath]'),
    'self-hosted Windows runner smoke should target only the OpenPath Windows runner labels'
  );
  assert.ok(
    smokeWorkflow.includes('openpath-windows-105'),
    'self-hosted Windows runner smoke should verify the expected OpenPath runner name'
  );
  assert.ok(
    smokeWorkflow.includes('actions/checkout@v6') &&
      smokeWorkflow.includes('persist-credentials: false'),
    'self-hosted Windows runner smoke should use checkout without persisted credentials'
  );
});

test('WEDU captive portal lab workflow is manual or nightly and restores the shared runner', () => {
  const workflow = readText('.github/workflows/wedu-captive-portal-lab.yml');
  const script = readText('scripts/run-wedu-captive-portal-lab-ci.sh');
  const controller = readText('scripts/lib/wedu-captive-portal-lab-controller.sh');

  assert.ok(workflow.includes('workflow_dispatch:'), 'WEDU lab should allow manual dispatch');
  assert.ok(workflow.includes('schedule:'), 'WEDU lab should run on a nightly schedule');
  assert.ok(
    !workflow.includes('pull_request:') && !workflow.includes('push:'),
    'WEDU lab must not run on pull requests or pushes'
  );
  assert.ok(
    workflow.includes('runs-on: [self-hosted, Linux, X64, proxmox, openpath]'),
    'WEDU lab should run from the Linux Proxmox controller, not the Windows runner it mutates'
  );
  assert.ok(
    workflow.includes('openpath-linux-102'),
    'WEDU lab should verify the expected Linux controller runner'
  );
  assert.ok(
    workflow.includes(
      "OPENPATH_WEDU_CI_PROXMOX_HOST: ${{ secrets.OPENPATH_WEDU_CI_PROXMOX_HOST || vars.OPENPATH_WEDU_CI_PROXMOX_HOST || 'whitelist-proxmox' }}"
    ),
    'WEDU lab should prefer a masked controller Proxmox SSH target configured outside the public repo'
  );
  assert.ok(
    workflow.includes('OPENPATH_WEDU_CI_SSH_PRIVATE_KEY') &&
      workflow.includes('OPENPATH_WEDU_CI_SSH_KEY_PATH') &&
      workflow.includes('chmod 600 "$key_path"'),
    'WEDU lab should install a masked Proxmox SSH identity before running controller mutations'
  );
  assert.ok(
    workflow.includes('actions/checkout@v6') && workflow.includes('persist-credentials: false'),
    'WEDU lab should use checkout without persisted credentials'
  );
  assert.ok(
    workflow.indexOf('uses: ./.github/actions/setup-node') >
      workflow.indexOf('actions/checkout@v6') &&
      workflow.indexOf('scripts/run-wedu-captive-portal-lab-ci.sh') >
        workflow.indexOf('uses: ./.github/actions/setup-node'),
    'WEDU lab should install Node dependencies before running the repo script'
  );
  assert.ok(
    workflow.includes('actions/upload-artifact@v7'),
    'WEDU lab should upload diagnostics even when the run fails'
  );
  assert.ok(
    workflow.includes('scripts/run-wedu-captive-portal-lab-ci.sh'),
    'WEDU lab workflow should delegate reversible VM operations to the repo script'
  );
  assert.ok(
    workflow.includes('cancel-in-progress: false'),
    'WEDU lab workflow should not cancel an in-flight VM restore'
  );

  assert.ok(
    script.includes('OPENPATH_WEDU_CI_WINDOWS_VMID:-110') &&
      script.includes('OPENPATH_WEDU_CI_WINDOWS_RUNNER_NAME:-}') &&
      script.includes('[ -z "$WINDOWS_RUNNER_NAME" ]'),
    'WEDU lab should default to dedicated VM 110 and skip runner checks when no runner is configured'
  );

  for (const required of [
    'trap cleanup EXIT',
    'LOCK_ACQUIRED=1',
    'openpath_wedu_acquire_remote_lock',
    'openpath_wedu_release_remote_lock',
    'stop_all_action_runner_services',
    'start_all_action_runner_services',
    'qm snapshot',
    'qm rollback',
    'bridge=vmbr10',
    'OPENPATH_WEDU_LAB_GATEWAY_TOKEN',
    'captive-portal-wedu-lab',
    'reset_gateway_captive',
    'wait_for_openpath_runner_online',
    '--proxmox-host',
    '--ssh-key-path',
  ]) {
    assert.ok(script.includes(required), `WEDU lab script should include ${required}`);
  }
  assert.ok(
    script.includes('github_api_get "repos/${repository}/actions/runners"') &&
      script.includes('get_openpath_runner_state_from_repository_runners') &&
      script.includes('get_openpath_runner_busy_from_current_repo_jobs') &&
      script.includes('get_windows_runner_service_state') &&
      script.includes('if [ "$state" = "online/busy=true" ]; then') &&
      script.includes("printf 'online/busy=false\\n'") &&
      script.includes('actions/runs?status=in_progress&per_page=100') &&
      script.includes('actions/runs/${run_id}/jobs?per_page=100') &&
      !script.includes('gh api') &&
      !script.includes('for cmd in ssh git python3 npm node iconv base64 gh ip curl; do'),
    'WEDU lab script should query runner state without requiring the GitHub CLI or repository-runner API access on the controller'
  );
  assert.ok(
    script.includes('LOCK_ACQUIRED=0') &&
      script.includes('if [ "$LOCK_ACQUIRED" -eq 1 ]; then') &&
      script.includes('reset_gateway_captive || CLEANUP_FAILED=1') &&
      script.includes(
        'openpath_wedu_release_remote_lock "$PROXMOX_HOST" "$REMOTE_LOCK_DIR" "$LOCK_OWNER"'
      ),
    'WEDU lab cleanup should only mutate the remote lab after the remote lock was acquired'
  );

  for (const required of [
    'OPENPATH_WEDU_CI_LOCK_TTL_SECONDS',
    'OPENPATH_WEDU_CI_FORCE_STALE_LOCK',
    'wedu-lock-metadata.json',
    'host',
    'pid',
    'write_lock_metadata',
    'stale WEDU lab lock',
    'OPENPATH_WEDU_OVERLAY_START_ATTEMPTS',
    'openpath_wedu_start_overlay_server',
    'LOCK_MODE="full-lab"',
  ]) {
    assert.ok(
      controller.includes(required) || script.includes(required),
      `WEDU lock/overlay contract should include ${required}`
    );
  }

  assert.ok(
    !script.includes('archive_url="$(start_overlay_server "$archive" "$guest_ip")"'),
    'WEDU lab should not start the overlay server inside command substitution because Bash waits for background jobs'
  );
  assert.ok(
    script.includes(
      'openpath_wedu_start_overlay_server "$ARTIFACT_DIR" "$HTTP_SERVER_LOG" "$archive" "$guest_ip"'
    ),
    'WEDU lab should keep the overlay server PID in the parent shell before downloading the archive from Windows'
  );
  assert.ok(
    !script.includes('ssh "$PROXMOX_HOST" "$@"'),
    'WEDU lab should shell-quote ssh command arguments before they cross the remote shell boundary'
  );
  assert.ok(
    controller.includes('function openpath_wedu_ssh_proxmox') &&
      controller.includes('StrictHostKeyChecking=accept-new') &&
      controller.includes('OPENPATH_WEDU_CI_SSH_KEY_PATH') &&
      controller.includes('IdentitiesOnly=yes') &&
      controller.includes('printf -v quoted_arg %q "$arg"') &&
      controller.includes('ssh "${ssh_options[@]}" "$host" "${quoted_args[*]}"') &&
      script.includes('openpath_wedu_ssh_proxmox "$PROXMOX_HOST" "$@"'),
    'WEDU lab should preserve arguments with spaces and safely bootstrap first-use SSH host keys'
  );
  assert.ok(
    controller.includes("subprocess.check_output(['git', '-C', root, 'ls-files', '-z'])") &&
      controller.includes('zipfile.ZipFile(archive,') &&
      script.includes('openpath_wedu_create_tracked_checkout_archive "$REPO_ROOT" "$archive"') &&
      !script.includes('git -C "$REPO_ROOT" archive --format=zip --output "$archive" HEAD'),
    'WEDU lab should package tracked working-tree files so local harness fixes are exercised before commit'
  );
  assert.ok(
    script.includes('source "$REPO_ROOT/scripts/lib/wedu-captive-portal-lab-controller.sh"') &&
      controller.includes('function openpath_wedu_stop_overlay_server') &&
      script.includes('openpath_wedu_stop_overlay_server "$HTTP_SERVER_PID"'),
    'WEDU lab controller helpers should live behind a shell module seam'
  );

  assert.ok(
    !workflow.includes('runs-on: [self-hosted, Windows') &&
      !script.includes('classroompath') &&
      !script.includes('ClassroomPath'),
    'OpenPath WEDU lab must avoid downstream runner coupling'
  );
});

test('WEDU cheap captive portal lanes are manual-only and cannot satisfy the full lab check', () => {
  const healthcheckWorkflow = readText('.github/workflows/wedu-gateway-healthcheck.yml');
  const smokeWorkflow = readText('.github/workflows/wedu-linux-client-smoke.yml');
  const fullWorkflow = readText('.github/workflows/wedu-captive-portal-lab.yml');
  const healthcheckScript = readText('scripts/wedu-captive-portal-gateway-healthcheck.sh');
  const smokeScript = readText('scripts/run-wedu-captive-portal-gateway-client-smoke.sh');
  const docs = readText('docs/testing/wedu-captive-portal-lab.md');

  assert.ok(
    fullWorkflow.includes('name: WEDU captive portal lab'),
    'full destructive lab check-run name must stay exact'
  );

  for (const [name, workflow] of [
    ['healthcheck', healthcheckWorkflow],
    ['linux-client-smoke', smokeWorkflow],
  ]) {
    assert.ok(workflow.includes('workflow_dispatch:'), `${name} should allow manual dispatch`);
    assert.ok(
      !workflow.includes('pull_request:') && !workflow.includes('push:'),
      `${name} must not run on pull requests or pushes`
    );
    assert.ok(
      !workflow.includes('name: WEDU captive portal lab'),
      `${name} must not reuse the full lab check-run name`
    );
  }

  assert.ok(
    !smokeWorkflow.includes('schedule:'),
    'linux-client-smoke should be manual-only (no schedule)'
  );
  assert.ok(
    healthcheckWorkflow.includes('schedule:') && healthcheckWorkflow.includes("cron: '7 * * * *'"),
    'healthcheck should run hourly via cron to catch gateway IP flushes early'
  );

  assert.ok(
    healthcheckWorkflow.includes('name: WEDU gateway healthcheck') &&
      smokeWorkflow.includes('name: WEDU Linux client smoke'),
    'cheap lanes should use distinct check-run names'
  );
  assert.ok(
    healthcheckScript.includes('"healthcheck"') && smokeScript.includes('"linux-client-smoke"'),
    'cheap lanes should acquire the shared remote WEDU lock with lane-specific modes'
  );
  assert.ok(
    healthcheckScript.includes('systemctl is-active --quiet wedu-captive-portal') &&
      healthcheckScript.includes('systemctl is-active --quiet dnsmasq') &&
      healthcheckScript.includes('systemctl is-active --quiet wedu-lab-firewall') &&
      healthcheckScript.includes('systemctl is-active --quiet wedu-lab-network'),
    'gateway healthcheck should verify the gateway services through QGA'
  );
  assert.ok(
    healthcheckScript.includes('ip -4 addr show') &&
      healthcheckScript.includes("grep -q '10\\\\.77\\\\.0\\\\.1/24'"),
    'gateway healthcheck should verify the gateway lab address through QGA'
  );
  assert.ok(
    healthcheckScript.includes("gateway_exec 'curl -fsS http://10.77.0.1/'") &&
      !healthcheckScript.includes('portal_body="$(curl -fsS "$GATEWAY_URL/"'),
    'gateway healthcheck should probe the portal body from inside VM 121 through QGA'
  );
  assert.ok(
    healthcheckScript.includes('CLEANUP_FAILED=0') &&
      healthcheckScript.includes(
        'set_gateway_mode /lab/authenticated >/dev/null || CLEANUP_FAILED=1'
      ) &&
      healthcheckScript.includes('if [ "$CLEANUP_FAILED" -ne 0 ]; then'),
    'gateway healthcheck should fail the job when cleanup cannot restore a previously authenticated gateway'
  );
  assert.ok(
    smokeScript.includes('Windows runner VM $WINDOWS_VMID is already attached to vmbr10') &&
      smokeScript.includes('vmbr10') &&
      smokeScript.includes('OPENPATH_WEDU_CI_LINUX_CLIENT_VMID'),
    'Linux client smoke should guard the real Windows runner before moving VM 104'
  );
  assert.ok(
    docs.includes('optional preflight only') && docs.includes('do not satisfy the promotion gate'),
    'docs should state cheap lanes are not release evidence'
  );
});

test('Codecov coverage uploads stay wired to active workflows and the README badge targets the app UI', () => {
  const readme = readText('README.md');
  const reusableTestWorkflow = readText('.github/workflows/reusable-test.yml');
  const reactSpaVitestConfig = readText('react-spa/vitest.config.ts');

  assert.ok(
    existsSync(resolve(projectRoot, '.github/workflows/coverage.yml')),
    'the repository should keep an active coverage workflow instead of a badge-only Codecov setup'
  );

  const coverageWorkflow = readText('.github/workflows/coverage.yml');

  assert.ok(
    readme.includes(
      '[![codecov](https://codecov.io/github/balejosg/openpath/graph/badge.svg)](https://app.codecov.io/github/balejosg/openpath)'
    ),
    'README.md should point the Codecov badge at the current Codecov app URL and GitHub badge path'
  );
  assert.ok(
    coverageWorkflow.includes('uses: ./.github/workflows/reusable-test.yml'),
    'coverage.yml should invoke the reusable coverage test workflow'
  );

  for (const testType of ['api', 'web', 'spa', 'shared', 'extension']) {
    assert.ok(
      coverageWorkflow.includes(`test-type: ${testType}`),
      `coverage.yml should run the ${testType} coverage lane`
    );
  }

  assert.ok(
    reusableTestWorkflow.includes(
      "description: 'Coverage lane to run (api, web, spa, shared, extension)'"
    ),
    'reusable-test.yml should restrict the reusable coverage workflow to the active Codecov lanes only'
  );
  assert.ok(
    reusableTestWorkflow.includes('case "${{ inputs.test-type }}" in'),
    'reusable-test.yml should resolve lane-specific coverage configuration in one place'
  );
  assert.ok(
    reusableTestWorkflow.includes('run: ${{ steps.lane.outputs.test_command }}'),
    'reusable-test.yml should run coverage lanes from the resolved lane configuration instead of per-lane duplicated steps'
  );
  assert.ok(
    reusableTestWorkflow.includes('files: ${{ steps.lane.outputs.coverage_file }}'),
    'reusable-test.yml should upload the Codecov report selected by the resolved lane configuration'
  );
  assert.ok(
    reusableTestWorkflow.includes('flags: ${{ steps.lane.outputs.coverage_flag }}'),
    'reusable-test.yml should upload the Codecov flag selected by the resolved lane configuration'
  );
  assert.ok(
    reusableTestWorkflow.includes('path: ${{ steps.lane.outputs.coverage_dir }}'),
    'reusable-test.yml should upload only the coverage artifact directory for the active lane'
  );
  assert.ok(
    reusableTestWorkflow.includes('fail_ci_if_error: true'),
    'reusable-test.yml should fail the coverage lane when Codecov upload fails'
  );
  assert.ok(
    reactSpaVitestConfig.includes("reporter: ['text', 'json', 'html', 'lcov']"),
    'react-spa coverage should emit the LCOV file consumed by the Codecov workflow'
  );
  assert.ok(
    reusableTestWorkflow.includes("image: ${{ inputs.test-type == 'api' && 'postgres:16' || '' }}"),
    'reusable-test.yml should only provision PostgreSQL for the API coverage lane'
  );
  assert.ok(
    reusableTestWorkflow.includes("if: steps.lane.outputs.needs_postgres == 'true'"),
    'reusable-test.yml should gate database migrations on the resolved lane configuration'
  );
  assert.ok(
    reusableTestWorkflow.includes('npm run db:migrate --workspace=@openpath/api'),
    'reusable-test.yml should migrate PostgreSQL-backed coverage lanes with versioned migrations'
  );
  assert.ok(
    !reusableTestWorkflow.includes('npm run drizzle:push --workspace=@openpath/api'),
    'reusable-test.yml should not mix db:push with versioned migrations in the same coverage lane'
  );
  assert.ok(
    reusableTestWorkflow.includes('build-shared: ${{ steps.lane.outputs.build_shared }}'),
    'reusable-test.yml should derive shared build dependencies from the lane configuration'
  );
  assert.ok(
    reusableTestWorkflow.includes('build-api: ${{ steps.lane.outputs.build_api }}'),
    'reusable-test.yml should derive API build dependencies from the lane configuration'
  );
  assert.ok(
    reusableTestWorkflow.includes('build-extension: ${{ steps.lane.outputs.build_extension }}'),
    'reusable-test.yml should derive extension build dependencies from the lane configuration'
  );
  assert.ok(
    reusableTestWorkflow.includes(
      'test_command=npm run test:coverage --workspace=@openpath/react-spa'
    ),
    'reusable-test.yml should collect React SPA coverage before uploading to Codecov'
  );
  assert.ok(
    reusableTestWorkflow.includes('coverage_flag=dashboard'),
    'reusable-test.yml should map the dashboard lane to the dashboard Codecov flag'
  );
  assert.ok(
    reusableTestWorkflow.includes('coverage_flag=firefox-extension'),
    'reusable-test.yml should map the extension lane to the firefox-extension Codecov flag'
  );
  assert.ok(
    reusableTestWorkflow.includes('build_extension=true'),
    'reusable-test.yml should build the Firefox extension assets for the API coverage lane because token-delivery tests assert Windows manifest entries from firefox-extension/dist'
  );
  assert.ok(
    !reusableTestWorkflow.includes("inputs.test-type == 'integration'"),
    'reusable-test.yml should stop carrying the old integration lane branches in the coverage workflow'
  );
  assert.ok(
    !reusableTestWorkflow.includes("inputs.test-type == 'bash'"),
    'reusable-test.yml should stop carrying the old bash lane branches in the coverage workflow'
  );
  assert.ok(
    !reusableTestWorkflow.includes(
      "if: inputs.test-type == 'api'\n        run: npm run test:coverage --workspace=@openpath/api\n        env:\n          NODE_ENV: test\n          DB_HOST: localhost\n          DB_PORT: 5432\n          DB_NAME: openpath\n          DB_USER: openpath\n          DB_PASSWORD: openpath_dev\n          JWT_SECRET: test-jwt-secret-for-ci-testing"
    ),
    'reusable-test.yml should not override JWT_SECRET in the API coverage lane because auth.test verifies the test-mode fallback secret path'
  );

  const ciWorkflow = readText('.github/workflows/ci.yml');
  assert.ok(
    ciWorkflow.includes('npm run db:migrate --workspace=@openpath/api'),
    'ci.yml should bootstrap PostgreSQL-backed API checks with versioned migrations'
  );
  assert.ok(
    !ciWorkflow.includes('npm run drizzle:push --workspace=@openpath/api'),
    'ci.yml should not mix db:push with db:migrate in the same PostgreSQL setup flow'
  );
});

test('delivery contracts run public request regressions before reporting success', () => {
  const ciWorkflow = readText('.github/workflows/ci.yml');
  const deliveryJobBlock = extractWorkflowJobBlock(ciWorkflow, 'test-delivery-contracts');
  const apiPackage = JSON.parse(readText('api/package.json'));

  assert.equal(
    apiPackage.scripts['test:public-requests'],
    'tsx scripts/run-node-test-suite.ts tests/lib/public-request-input.test.ts tests/api-submit-routes.test.ts tests/machine-request-admission.service.test.ts tests/routes/public-requests.test.ts',
    'the API package should expose a focused public request contract suite for CI'
  );
  assert.ok(
    deliveryJobBlock.includes('id: run-public-request-contracts'),
    'ci.yml should give the public request contract step a stable id'
  );
  assert.ok(
    deliveryJobBlock.includes('npm run test:public-requests --workspace=@openpath/api'),
    'ci.yml should run public request contracts in the delivery-contract lane'
  );
  assert.ok(
    deliveryJobBlock.includes('steps.run-public-request-contracts.outcome'),
    'ci.yml should include public request contracts in the delivery-contract lane outcome'
  );
});

test('required Windows CI runs Pester in an untracked child host without success shortcuts', () => {
  const ciWorkflow = readText('.github/workflows/ci.yml');
  const linuxJobBlock = extractWorkflowJobBlock(ciWorkflow, 'test-linux-dnsmasq');
  const runnerPesterWorkflow = readText('.github/workflows/windows-runner-pester.yml');
  const windowsJobBlock = extractWorkflowJobBlock(runnerPesterWorkflow, 'test-windows');
  const windowsHostedJobBlock = extractWorkflowJobBlock(ciWorkflow, 'test-windows-hosted');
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

  assert.ok(
    ciWorkflow.includes('linux_bound: ${{ steps.filter.outputs.linux_bound }}'),
    'ci.yml should publish a dedicated linux_bound output from Detect Relevant Changes'
  );
  assert.ok(
    ciWorkflow.includes('windows_bound: ${{ steps.filter.outputs.windows_bound }}'),
    'ci.yml should publish a dedicated windows_bound output from Detect Relevant Changes'
  );
  const detectBlock = extractWorkflowJobBlock(ciWorkflow, 'detect-relevant-changes');
  assert.ok(
    detectBlock.includes('node scripts/select-ci-lanes.mjs') &&
      detectBlock.includes('--workflow ci') &&
      detectBlock.includes('--output "$GITHUB_OUTPUT"'),
    'ci.yml should route changed paths through the lane selector'
  );
  assert.ok(
    detectBlock.includes('name: Resolve push diff base') &&
      detectBlock.includes('scripts/select-e2e-tests-diff-base.mjs') &&
      detectBlock.includes('--workflow ci.yml') &&
      detectBlock.includes('PUSH_DIFF_BASE_SHA: ${{ steps.diff-base.outputs.base_sha }}') &&
      detectBlock.includes('PUSH_DIFF_BASE_REASON: ${{ steps.diff-base.outputs.base_reason }}'),
    'ci.yml should resolve the push diff base from the last successful run'
  );
  assert.ok(
    !detectBlock.includes('grep -Eq'),
    'the ci detect job should not keep inline lane rules after moving to the selector'
  );
  assert.ok(
    !ciWorkflow.includes('github.event.before'),
    'ci.yml must not fall back to the previous push SHA, which drops coverage after failed runs'
  );

  assert.ok(
    windowsJobBlock.includes('runs-on: [self-hosted, Windows, X64, proxmox, openpath]'),
    'windows-runner-pester.yml should run the Pester lane on the pinned OpenPath self-hosted Windows runner'
  );
  assert.ok(
    !ciWorkflow.includes('runs-on: [self-hosted'),
    'ci.yml should not wait for the single self-hosted Windows runner'
  );
  assert.ok(
    windowsJobBlock.includes('timeout-minutes: 25'),
    'ci.yml should cap the required Windows Pester lane while leaving enough teardown margin after the isolated Pester timeout'
  );
  assert.ok(
    !ciWorkflow.includes('runs-on: windows-2022'),
    'ci.yml should stop pinning the required Windows Pester lane to windows-2022'
  );
  assert.ok(
    !windowsJobBlock.includes('runs-on: windows-2025'),
    'ci.yml should keep the required Windows Pester lane off windows-2025 once the self-hosted runner is available'
  );
  assert.ok(
    !ciWorkflow.includes('persist-credentials: true'),
    'ci.yml should not persist checkout credentials because the required CI lanes do not need authenticated git after checkout'
  );
  assert.ok(
    linuxJobBlock.includes("if: needs.detect-relevant-changes.outputs.linux_bound == 'true'"),
    'ci.yml should gate the Linux lane on the dedicated linux_bound output'
  );
  assert.ok(
    linuxJobBlock.includes('timeout-minutes: 25'),
    'ci.yml should cap the Linux BATS lane so a hung agent test cannot block release evidence indefinitely'
  );
  assert.ok(
    linuxJobBlock.includes('uses: actions/checkout@v6'),
    'ci.yml should keep the Linux lane on actions/checkout because the Windows-specific checkout workaround should stay isolated to the required Pester job'
  );
  assert.ok(
    linuxJobBlock.includes('persist-credentials: false'),
    'ci.yml should disable persisted checkout credentials for the Linux lane checkout'
  );
  assert.ok(
    windowsJobBlock.includes("if: needs.detect-relevant-changes.outputs.windows_bound == 'true'"),
    'ci.yml should gate the Windows lane on the dedicated windows_bound output'
  );
  assert.ok(
    windowsJobBlock.includes('uses: actions/checkout@v6'),
    'ci.yml should use the standard checkout action again inside the Windows lane'
  );
  assert.ok(
    windowsJobBlock.includes('persist-credentials: false'),
    'ci.yml should disable persisted checkout credentials for the Windows lane checkout'
  );
  assert.ok(
    !ciWorkflow.includes('runs-on: windows-latest'),
    'ci.yml should avoid windows-latest for the required Windows Pester lane'
  );
  assert.ok(
    !windowsJobBlock.includes('GITHUB_STEP_SUMMARY'),
    'ci.yml should avoid inline Windows step summary processing in the required Pester job'
  );
  assert.ok(
    !ciWorkflow.includes('name: Upload test results'),
    'ci.yml should keep artifact upload out of the required Windows Pester lane'
  );
  assert.ok(
    !windowsJobBlock.includes('name: Install Pester'),
    'ci.yml should not install Pester in the tracked Actions shell because PowerShellGet can leave runner-tracked Windows helpers behind'
  );
  assert.ok(
    windowsJobBlock.includes('tests/e2e/ci/run-windows-pester-isolated.ps1'),
    'ci.yml should run Windows Pester through the isolated helper'
  );
  assert.ok(
    windowsHostedJobBlock.includes('runs-on: windows-2025'),
    'ci.yml should run the hosted Windows Pester gate on GitHub-hosted Windows capacity'
  );
  assert.ok(
    !windowsHostedJobBlock.includes('continue-on-error: true'),
    'ci.yml should fail the required hosted Windows Pester gate instead of treating it as advisory'
  );
  assert.ok(
    windowsHostedJobBlock.includes('timeout-minutes: 20'),
    'ci.yml should keep the hosted Windows gate bounded so genuine stalls fail'
  );
  assert.ok(
    windowsHostedJobBlock.includes(
      "if: needs.detect-relevant-changes.outputs.windows_bound == 'true'"
    ),
    'ci.yml should run the hosted Windows gate automatically for Windows-bound changes'
  );
  assert.ok(
    !windowsHostedJobBlock.includes("github.event_name == 'workflow_dispatch'"),
    'ci.yml should not leave the hosted Windows gate manual-only after promotion'
  );
  assert.ok(
    windowsHostedJobBlock.includes('outputs:') &&
      windowsHostedJobBlock.includes('tests_passed: ${{ steps.job-status.outputs.tests_passed }}'),
    'ci.yml should publish the hosted Windows Pester outcome for CI Success'
  );
  assert.ok(
    windowsHostedJobBlock.includes('tests/e2e/ci/run-windows-pester-isolated.ps1') &&
      windowsHostedJobBlock.includes(
        '-ResultsPath windows-hosted-results-${{ matrix.shard }}.xml'
      ) &&
      windowsHostedJobBlock.includes('-TimeoutSeconds 840') &&
      windowsHostedJobBlock.includes('-ShardIndex ${{ matrix.shard }}') &&
      windowsHostedJobBlock.includes('-ShardCount 6'),
    'ci.yml should run deterministic isolated Pester shards in hosted mode with distinct result paths'
  );
  assert.ok(
    windowsJobBlock.includes('shard: [1, 2, 3, 4, 5, 6]') &&
      windowsHostedJobBlock.includes('shard: [1, 2, 3, 4, 5, 6]') &&
      windowsJobBlock.includes('-ShardIndex ${{ matrix.shard }}') &&
      windowsJobBlock.includes('-ShardCount 6'),
    'the hosted gate and the runner lane should cover the same six deterministic shards'
  );
  assert.ok(
    windowsHostedJobBlock.includes(
      "TESTS_PASSED: ${{ steps.run-windows-unit-tests.outcome == 'success' && 'true' || 'false' }}"
    ) && windowsHostedJobBlock.includes('"tests_passed=$env:TESTS_PASSED" >> $env:GITHUB_OUTPUT'),
    'ci.yml should derive and emit the hosted Windows Pester outcome through a stable output'
  );
  assert.ok(
    !windowsHostedJobBlock.includes('reset-self-hosted-windows-runner.ps1') &&
      !windowsHostedJobBlock.includes('Prepare self-hosted Windows runner state') &&
      !windowsHostedJobBlock.includes('Restore self-hosted Windows runner state'),
    'ci.yml should not run persistent self-hosted cleanup against the ephemeral hosted runner'
  );
  assert.ok(
    windowsHostedJobBlock.includes('name: Report hosted Windows context') &&
      windowsHostedJobBlock.includes('GITHUB_STEP_SUMMARY') &&
      windowsHostedJobBlock.includes('RUNNER_NAME') &&
      windowsHostedJobBlock.includes('RUNNER_ENVIRONMENT'),
    'ci.yml should emit runner context for hosted Windows timing samples'
  );
  const ciSuccessBlock = ciWorkflow.slice(ciWorkflow.indexOf('  ci-success:\n'));
  assert.ok(
    ciSuccessBlock.startsWith('  ci-success:\n') &&
      /needs:\s*\[\s*detect-relevant-changes,\s*test-linux-dnsmasq,\s*test-windows-hosted,\s*test-delivery-contracts,?\s*\]/.test(
        ciSuccessBlock
      ),
    'CI Success should require the hosted Windows Pester gate and not the self-hosted lane'
  );
  assert.ok(
    ciSuccessBlock.includes('needs.test-windows-hosted.result') &&
      ciSuccessBlock.includes('needs.test-windows-hosted.outputs.tests_passed') &&
      ciSuccessBlock.includes('Hosted Windows Agent Tests (Pester)'),
    'CI Success should fail when the hosted Windows Pester gate fails, cancels, or does not report passing tests'
  );
  assert.ok(
    windowsJobBlock.includes('name: Prepare self-hosted Windows runner state') &&
      windowsJobBlock.includes('name: Restore self-hosted Windows runner state') &&
      windowsJobBlock.includes('tests/e2e/ci/reset-self-hosted-windows-runner.ps1'),
    'windows-runner-pester.yml should reset persistent self-hosted Windows state before and after the Pester lane'
  );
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
  assert.ok(
    windowsRunnerReset.includes('AcrylicDNSProxySvc') &&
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
    windowsRunnerReset.includes('Stop-Service -Name $acrylicServiceName') &&
      !windowsRunnerReset.includes('sc.exe delete $acrylicServiceName') &&
      !windowsRunnerReset.includes('Acrylic DNS Proxy",') &&
      !windowsRunnerReset.includes("Acrylic DNS Proxy'"),
    'the self-hosted Windows reset helper should preserve runner-provisioned Acrylic binaries and service for fast Windows lanes'
  );
  assert.ok(
    !windowsJobBlock.includes('git init .'),
    'ci.yml should not keep the manual Windows checkout workaround once the lane returns to the direct Pester pattern'
  );
  assert.ok(
    !windowsJobBlock.includes('git fetch --no-tags --depth=1 origin'),
    'ci.yml should not keep the manual Windows fetch workaround once the lane returns to the direct Pester pattern'
  );
  assert.ok(
    !ciWorkflow.includes('tests/e2e/ci/run-windows-unit-tests.ps1'),
    'ci.yml should stop routing the Windows lane through the isolated CI helper'
  );
  assert.ok(
    !ciWorkflow.includes('manage-windows-job-processes.ps1'),
    'ci.yml should stop routing the Windows lane through the old process cleanup helper'
  );
  assert.ok(
    !ciWorkflow.includes('tests/e2e/ci/report-windows-processes.ps1') &&
      !ciWorkflow.includes('tests\\e2e\\ci\\report-windows-processes.ps1'),
    'ci.yml should keep live Windows process diagnostics out of the required Pester lane'
  );
  assert.ok(
    !ciWorkflow.includes('name: Capture Windows job process baseline'),
    'ci.yml should not capture a Windows process baseline once the lane returns to the direct Pester pattern'
  );
  assert.ok(
    !ciWorkflow.includes('name: Clean Windows orphaned shells'),
    'ci.yml should not run the explicit Windows orphan cleanup step once the lane returns to the direct Pester pattern'
  );
  assert.ok(
    !ciWorkflow.includes('name: Re-scan Windows processes after idle delay'),
    'ci.yml should not re-scan the Windows process table once the lane returns to the direct Pester pattern'
  );
  assert.ok(
    !windowsJobBlock.includes('name: Report Windows process diagnostics'),
    'ci.yml should not re-run WMI process diagnostics immediately before runner orphan cleanup'
  );
  assert.ok(
    ciWorkflow.includes(
      'outputs:\n      tests_passed: ${{ steps.job-status.outputs.tests_passed }}'
    ),
    'ci.yml should expose explicit tests_passed outputs for required CI lanes'
  );
  assert.ok(
    windowsHostedJobBlock.includes('name: Record hosted Windows lane outcome'),
    'ci.yml should record an explicit Windows lane outcome instead of trusting needs.test-windows-hosted.result'
  );
  assert.ok(
    !windowsJobBlock.includes('shell: bash'),
    'ci.yml should avoid bash in the Windows lane'
  );
  assert.ok(
    !windowsJobBlock.includes('shell: cmd'),
    'ci.yml should not route the Windows lane through cmd once the direct pwsh Pester pattern is restored'
  );
  assert.ok(
    windowsJobBlock.includes('shell: pwsh'),
    'ci.yml should use pwsh only as the short-lived parent for the isolated Pester runner'
  );
  assert.ok(
    windowsPesterRunner.includes('Set-StrictMode -Off'),
    'the isolated Pester child should preserve the legacy non-strict Pester runtime used by the required Windows suite'
  );
  assert.ok(
    !windowsJobBlock.includes('report-windows-processes.ps1'),
    'ci.yml should not run live WMI process diagnostics in the required Windows lane because those diagnostics can keep the hosted runner in orphan cleanup'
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
    windowsPesterShardPlan.includes("$heavySuiteName = 'Windows.AppControl.Tests.ps1'") &&
      windowsPesterShardPlan.includes('$remainingSuitePaths') &&
      windowsPesterShardPlan.includes('$heavyPartitionTags') &&
      windowsPesterShardPlan.includes('AppControlShardA1') &&
      windowsPesterShardPlan.includes('AppControlShardB2') &&
      windowsPesterShardPlan.includes('needs at least'),
    'the Windows Pester shard plan should reserve the measured four-way AppControl split and fail closed below six shards'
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
    !windowsJobBlock.includes('continue-on-error'),
    'a failed shard should turn the Windows Runner Pester run red: that run is the only verdict of the lane'
  );
  assert.ok(
    !windowsJobBlock.includes('name: Hold successful Windows lane until timeout cancellation'),
    'ci.yml should not use a timeout-cancellation sentinel as the expected Windows success path'
  );
  assert.ok(
    !windowsJobBlock.includes('Start-Sleep -Seconds 3600'),
    'ci.yml should not intentionally sleep the Windows lane until timeout'
  );
  assert.ok(
    !windowsJobBlock.includes('name: Write Windows success marker'),
    'ci.yml should not require a Windows success-marker workaround for normal green CI'
  );
  assert.ok(
    !windowsJobBlock.includes('Set-Content -Path ci/windows-tests-passed.txt -Value success'),
    'ci.yml should not materialize a Windows success marker file in the workspace'
  );
  assert.ok(
    !windowsJobBlock.includes('Out-File -FilePath $env:GITHUB_OUTPUT'),
    'ci.yml should avoid the more error-prone multi-line Out-File pattern in the Windows lane outcome step'
  );
  assert.ok(
    ciWorkflow.includes('needs.test-windows-hosted.outputs.tests_passed'),
    'ci.yml should drive the CI summary gate from the recorded Windows lane output'
  );
  assert.ok(
    ciWorkflow.includes('tests passed, but the hosted Windows job ended as'),
    'ci.yml should report runner teardown or timeout separately when Pester passed but the job result failed'
  );
  assert.ok(
    ciWorkflow.includes('[[ "${{ needs.test-windows-hosted.result }}" == "success" ]] && \\'),
    'ci.yml should require a normal successful Windows job result before accepting the Windows lane output'
  );
  assert.ok(
    !ciWorkflow.includes('[[ "${{ needs.test-windows-hosted.result }}" == "cancelled" ]]'),
    'ci.yml should not treat a cancelled Windows lane as a successful CI outcome'
  );
  assert.ok(
    ciWorkflow.includes('CI Success is the canonical required signal for this workflow. Each lane'),
    'ci.yml should document in the summary job why CI Success is the canonical required signal'
  );
  assert.ok(
    !ciWorkflow.includes('workflow run may finish with a global cancelled conclusion'),
    'ci.yml should not document cancellation as an expected green path'
  );
  assertMainPushWithoutPathFilter(
    ciWorkflow,
    'ci.yml',
    'ci.yml should run on every main push, including release-please metadata changes'
  );
  assert.ok(
    !ciWorkflow.includes('name: Inspect Windows success marker'),
    'ci.yml should not query Windows marker-step metadata to recover a cancelled lane'
  );
  assert.ok(
    ciWorkflow.split('actions/upload-artifact@v7').length - 1 === 1 &&
      runnerPesterWorkflow.split('actions/upload-artifact@v7').length - 1 === 1 &&
      runnerPesterWorkflow.includes('name: windows-pester-progress-${{ matrix.shard }}') &&
      ciWorkflow.includes('name: windows-hosted-pester-progress-${{ matrix.shard }}'),
    'the Windows Pester lanes may upload only their Phase 5.3 progress artifacts'
  );
  assert.ok(
    !ciWorkflow.includes('actions/download-artifact@v4'),
    'ci.yml should avoid artifact downloads in the summary job'
  );
  assert.ok(
    !ciWorkflow.includes('windows_success_marker_restored'),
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
      browserTest.includes('Join-Path $PSScriptRoot ".." "lib"'),
      `${relativePath} should resolve browser module paths from PSScriptRoot inside the executable Pester scope`
    );
  }
});

test('ci success fails closed when change detection fails or is cancelled', () => {
  const ciWorkflow = readText('.github/workflows/ci.yml');
  const ciSuccessBlock = extractWorkflowJobBlock(ciWorkflow, 'ci-success');

  assert.ok(
    ciSuccessBlock.includes('needs.detect-relevant-changes.result'),
    'CI Success should inspect the change detection job result'
  );

  for (const result of ['failure', 'cancelled']) {
    assert.match(
      ciSuccessBlock,
      new RegExp(`\\$\\{\\{ needs\\.detect-relevant-changes\\.result \\}\\}" == "${result}"`),
      `CI Success should treat a ${result} change detection job as a failure`
    );
  }

  const changeDetectionCheckIndex = ciSuccessBlock.indexOf('needs.detect-relevant-changes.result');
  const linuxCheckIndex = ciSuccessBlock.indexOf('needs.test-linux-dnsmasq.result');
  const passedMessageIndex = ciSuccessBlock.indexOf('All CI checks passed');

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
  const workflow = readText('.github/workflows/installer-contracts.yml');
  const detectBlock = extractWorkflowJobBlock(workflow, 'detect-relevant-changes');

  assert.match(
    detectBlock,
    /permissions:\n\s+actions: read\n\s+contents: read/,
    'installer lane selection should keep actions: read for the push diff base lookup'
  );
  assert.ok(
    detectBlock.includes('node scripts/select-ci-lanes.mjs') &&
      detectBlock.includes('--workflow installer-contracts') &&
      detectBlock.includes('--base-sha "$PUSH_DIFF_BASE_SHA"') &&
      detectBlock.includes('--output "$GITHUB_OUTPUT"'),
    'installer-contracts.yml should route changed paths through the lane selector'
  );
  assert.ok(
    detectBlock.includes('name: Resolve push diff base') &&
      detectBlock.includes('scripts/select-e2e-tests-diff-base.mjs') &&
      detectBlock.includes('--workflow installer-contracts.yml') &&
      detectBlock.includes('PUSH_DIFF_BASE_SHA: ${{ steps.diff-base.outputs.base_sha }}') &&
      detectBlock.includes('PUSH_DIFF_BASE_REASON: ${{ steps.diff-base.outputs.base_reason }}'),
    'installer-contracts.yml should resolve the push diff base from the last successful run'
  );
  assert.ok(
    !detectBlock.includes('grep -Eq'),
    'the installer detect job should not keep inline lane rules after moving to the selector'
  );
  assert.ok(
    !workflow.includes('github.event.before'),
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
    /The required Windows Pester coverage now uses two gates: the pinned self-hosted\s+OpenPath Windows runner and a GitHub-hosted `windows-2025` runner\./,
    'AGENTS.md should document the active double Windows Pester gate'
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

test('Linux E2E lanes restore the shared Playwright browser cache', () => {
  const setupNodeAction = readText('.github/actions/setup-node/action.yml');
  const e2eWorkflow = readText('.github/workflows/e2e-tests.yml');

  assert.ok(
    setupNodeAction.includes('cache-playwright:'),
    'setup-node should expose an opt-in Playwright browser cache'
  );
  assert.ok(
    setupNodeAction.includes('path: ~/.cache/ms-playwright'),
    'setup-node should cache the standard Linux Playwright browser directory'
  );
  assert.ok(
    setupNodeAction.includes(
      "key: ${{ runner.os }}-playwright-${{ hashFiles('package-lock.json', 'react-spa/package.json') }}"
    ),
    'setup-node should key the Playwright cache from the lockfile and browser-owning workspace manifest'
  );
  assert.ok(
    e2eWorkflow.includes('cache-playwright: true'),
    'Linux E2E jobs should opt into the shared Playwright browser cache'
  );
});

test('setup-node supports extra lockfiles for npm cache keys', () => {
  const setupNodeAction = readText('.github/actions/setup-node/action.yml');
  const e2eWorkflow = readText('.github/workflows/e2e-tests.yml');
  const windowsStudentPolicyBlock = extractWorkflowJobBlock(e2eWorkflow, 'windows-student-policy');

  assert.match(
    setupNodeAction,
    /cache-dependency-path:[\s\S]*default: '\.\/package-lock\.json'/,
    'setup-node should expose a defaulted cache-dependency-path input'
  );
  assert.match(
    setupNodeAction,
    /cache-dependency-path: \$\{\{ inputs\.cache-dependency-path \}\}/,
    'setup-node should forward the cache-dependency-path input to actions/setup-node'
  );
  assert.match(
    windowsStudentPolicyBlock,
    /cache-dependency-path: \|[\s\S]*package-lock\.json[\s\S]*tests\/selenium\/package-lock\.json/,
    'Windows student-policy should include both root and Selenium lockfiles in the npm cache key'
  );
});

test('E2E workflow gates expensive platform lanes on targeted changed paths', () => {
  const e2eWorkflow = readText('.github/workflows/e2e-tests.yml');
  const linuxE2eBlock = extractWorkflowJobBlock(e2eWorkflow, 'linux-e2e');
  const windowsE2eBlock = extractWorkflowJobBlock(e2eWorkflow, 'windows-e2e');
  const linuxStudentPolicyBlock = extractWorkflowJobBlock(e2eWorkflow, 'linux-student-policy');
  const windowsStudentPolicyBlock = extractWorkflowJobBlock(e2eWorkflow, 'windows-student-policy');
  const windowsCaptivePortalBlock = extractWorkflowJobBlock(
    e2eWorkflow,
    'windows-captive-portal-navigation'
  );

  assert.match(
    e2eWorkflow,
    /workflow_dispatch:\s*\n\s+inputs:\s*\n[\s\S]*platform:\s*\n[\s\S]*default: windows[\s\S]*options:\s*\n\s+- all\s*\n\s+- linux\s*\n\s+- windows/,
    'manual E2E diagnostics should expose a platform selector defaulting to Windows'
  );
  assert.match(
    e2eWorkflow,
    /workflow_dispatch:[\s\S]*suite:\s*\n[\s\S]*default: student-policy[\s\S]*options:\s*\n\s+- all\s*\n\s+- e2e\s*\n\s+- student-policy/,
    'manual E2E diagnostics should expose a suite selector defaulting to student-policy'
  );
  assert.match(
    e2eWorkflow,
    /workflow_dispatch:[\s\S]*suite:\s*\n[\s\S]*options:\s*\n\s+- all\s*\n\s+- e2e\s*\n\s+- student-policy\s*\n\s+- captive-portal/,
    'manual E2E diagnostics should expose the synthetic captive-portal suite'
  );
  assert.match(
    e2eWorkflow,
    /workflow_dispatch:[\s\S]*student_policy_sse_group:\s*\n[\s\S]*default: auto[\s\S]*options:\s*\n\s+- auto\s*\n\s+- full\s*\n\s+- request-lifecycle\s*\n\s+- path-blocking\s*\n\s+- exemptions/,
    'manual Windows student-policy diagnostics should expose an SSE scenario group selector defaulting to auto'
  );
  for (const outputName of [
    'linux_e2e',
    'windows_e2e',
    'linux_student_policy',
    'windows_student_policy',
    'windows_captive_portal',
    'linux_contract_scenarios',
    'windows_contract_scenarios',
  ]) {
    const outputExpression = `${outputName}: \${{ steps.filter.outputs.${outputName} }}`;
    assert.ok(
      e2eWorkflow.includes(outputExpression),
      `e2e-tests.yml should expose ${outputName} from Detect Relevant Changes`
    );
  }

  assert.ok(
    e2eWorkflow.includes('release_infra_only: ${{ steps.filter.outputs.release_infra_only }}'),
    'e2e-tests.yml should expose release_infra_only from Detect Relevant Changes'
  );

  const detectBlock = extractWorkflowJobBlock(e2eWorkflow, 'detect-relevant-changes');
  assert.ok(
    detectBlock.includes('node scripts/select-ci-lanes.mjs') &&
      detectBlock.includes('--workflow e2e-tests') &&
      detectBlock.includes('--output "$GITHUB_OUTPUT"') &&
      detectBlock.includes('--summary "$GITHUB_STEP_SUMMARY"'),
    'e2e-tests.yml should route changed paths through the lane selector'
  );
  assert.ok(
    !detectBlock.includes('grep -Eq'),
    'the E2E detect job should not keep inline lane rules after moving to the selector'
  );
  assert.ok(
    detectBlock.includes('PUSH_DIFF_BASE_SHA: ${{ steps.diff-base.outputs.base_sha }}') &&
      detectBlock.includes('PUSH_DIFF_BASE_REASON: ${{ steps.diff-base.outputs.base_reason }}'),
    'changed-path detection should consume the resolved diff base and its reason'
  );
  assert.ok(
    detectBlock.includes('EVENT_NAME: ${{ github.event_name }}') &&
      detectBlock.includes('PR_BASE_SHA: ${{ github.event.pull_request.base.sha }}') &&
      detectBlock.includes('PR_HEAD_SHA: ${{ github.event.pull_request.head.sha }}') &&
      detectBlock.includes('HEAD_SHA: ${{ github.sha }}') &&
      detectBlock.includes('MANUAL_PLATFORM: ${{ github.event.inputs.platform }}') &&
      detectBlock.includes('MANUAL_SUITE: ${{ github.event.inputs.suite }}') &&
      detectBlock.includes('MANUAL_SSE_GROUP: ${{ github.event.inputs.student_policy_sse_group }}'),
    'the selector should receive event, diff base and manual inputs through env'
  );
  assert.ok(
    linuxE2eBlock.includes("needs.detect-relevant-changes.outputs.linux_e2e == 'true'"),
    'linux-e2e should run only for Linux E2E relevant changes'
  );
  assertMainPushWithoutPathFilter(
    e2eWorkflow,
    'e2e-tests.yml',
    'E2E should run on every main push, including Debian package and tests/** changes, so release quality gates always find the same-commit E2E Summary'
  );
  assert.ok(
    windowsE2eBlock.includes("needs.detect-relevant-changes.outputs.windows_e2e == 'true'"),
    'windows-e2e should run only for Windows E2E relevant changes'
  );
  assert.ok(
    windowsE2eBlock.includes('runs-on: [self-hosted, Windows, X64, proxmox, openpath]'),
    'windows-e2e should run on the pinned OpenPath self-hosted Windows runner'
  );
  assert.ok(
    !windowsE2eBlock.includes('${{ matrix.os }}') && !windowsE2eBlock.includes('matrix:'),
    'windows-e2e should not keep a hosted-runner matrix after moving to the pinned self-hosted Windows runner'
  );
  assert.ok(
    windowsE2eBlock.includes('name: Prepare self-hosted Windows runner state') &&
      windowsE2eBlock.includes('name: Restore self-hosted Windows runner state') &&
      windowsE2eBlock.includes('tests/e2e/ci/reset-self-hosted-windows-runner.ps1'),
    'windows-e2e should reset persistent self-hosted Windows state before and after the installer flow'
  );
  assert.ok(
    linuxStudentPolicyBlock.includes(
      "needs.detect-relevant-changes.outputs.linux_student_policy == 'true'"
    ),
    'linux-student-policy should run only for Linux student-policy relevant changes'
  );
  assert.ok(
    windowsStudentPolicyBlock.includes(
      "needs.detect-relevant-changes.outputs.windows_student_policy == 'true'"
    ),
    'windows-student-policy should run only for Windows student-policy relevant changes'
  );
  assert.ok(
    windowsCaptivePortalBlock.includes(
      "needs.detect-relevant-changes.outputs.windows_captive_portal == 'true'"
    ),
    'windows-captive-portal-navigation should run only for captive-portal relevant changes'
  );
  assert.ok(
    e2eWorkflow.includes(
      'windows_captive_portal: ${{ steps.filter.outputs.windows_captive_portal }}'
    ),
    'e2e-tests.yml should expose the selected Windows captive-portal lane'
  );
  assert.ok(
    e2eWorkflow.includes(
      'windows_student_policy_sse_group: ${{ steps.filter.outputs.windows_student_policy_sse_group }}'
    ),
    'e2e-tests.yml should expose the selected Windows student-policy SSE group'
  );
  assert.ok(
    e2eWorkflow.includes(
      'windows_student_policy_sse_reason: ${{ steps.filter.outputs.windows_student_policy_sse_reason }}'
    ),
    'e2e-tests.yml should expose the Windows student-policy SSE routing reason'
  );
  for (const [selector, result] of [
    ['windows_e2e', 'windows-e2e'],
    ['windows_student_policy', 'windows-student-policy'],
    ['windows_contract_scenarios', 'windows-contract-scenarios'],
  ]) {
    assert.ok(
      e2eWorkflow.includes(
        `"\${{ needs.detect-relevant-changes.outputs.${selector} }}" == "true" && "\${{ needs.${result}.result }}" != "success"`
      ),
      `a selected ${result} security lane must fail the summary for skipped or any non-success result`
    );
  }
  assert.ok(
    windowsStudentPolicyBlock.includes(
      'OPENPATH_WINDOWS_STUDENT_SSE_GROUP: ${{ needs.detect-relevant-changes.outputs.windows_student_policy_sse_group }}'
    ),
    'windows-student-policy should pass the selected SSE group to the runner'
  );
  assert.ok(
    windowsStudentPolicyBlock.includes('runs-on: [self-hosted, Windows, X64, full-windows]'),
    'windows-student-policy should run on the pinned full Windows client runner (the strict runtime baseline needs the AppX inventory); the dedicated label keeps generic Windows jobs off the full client image'
  );
  assert.ok(
    windowsStudentPolicyBlock.includes('timeout-minutes: 70'),
    'windows-student-policy should leave enough job budget for full Windows Selenium, fallback propagation, and browser-boundary probes'
  );
  assert.ok(
    windowsCaptivePortalBlock.includes('runs-on: [self-hosted, Windows, X64, proxmox, openpath]'),
    'windows-captive-portal-navigation should run on the pinned OpenPath self-hosted Windows runner'
  );
  assert.ok(
    windowsCaptivePortalBlock.includes('name: Acquire shared Windows runner lock') &&
      windowsCaptivePortalBlock.includes('name: Release shared Windows runner lock') &&
      windowsCaptivePortalBlock.includes('tests/e2e/ci/acquire-shared-windows-runner-lock.ps1') &&
      windowsCaptivePortalBlock.includes('tests/e2e/ci/release-shared-windows-runner-lock.ps1'),
    'windows-captive-portal-navigation should acquire and release the shared Windows runner lock'
  );
  assert.ok(
    windowsCaptivePortalBlock.includes('name: Prepare self-hosted Windows runner state') &&
      windowsCaptivePortalBlock.includes('name: Restore self-hosted Windows runner state') &&
      windowsCaptivePortalBlock.includes('tests/e2e/ci/reset-self-hosted-windows-runner.ps1'),
    'windows-captive-portal-navigation should reset persistent self-hosted Windows state before and after the direct diagnostic'
  );
  assert.ok(
    windowsCaptivePortalBlock.includes(
      'pwsh -NoProfile -ExecutionPolicy Bypass -File tests/e2e/ci/run-windows-captive-portal-navigation.ps1'
    ) &&
      windowsCaptivePortalBlock.includes(
        '-ArtifactsRoot tests/e2e/artifacts/windows-captive-portal-navigation'
      ) &&
      !windowsCaptivePortalBlock.includes('npm run diagnostics:windows:direct'),
    'windows-captive-portal-navigation should run the synthetic captive-portal harness directly on the locked Windows runner'
  );
  assert.ok(
    windowsCaptivePortalBlock.includes('actions/upload-artifact@v7') &&
      windowsCaptivePortalBlock.includes('tests/e2e/artifacts/windows-captive-portal-navigation') &&
      windowsCaptivePortalBlock.includes('captive-portal-navigation'),
    'windows-captive-portal-navigation should upload direct diagnostic artifacts'
  );

  const linuxContractBlock = extractWorkflowJobBlock(e2eWorkflow, 'linux-contract-scenarios');
  assert.ok(
    linuxContractBlock.includes(
      "needs.detect-relevant-changes.outputs.linux_contract_scenarios == 'true'"
    ),
    'linux-contract-scenarios should run only for contract-scenario relevant changes'
  );

  const windowsContractBlock = extractWorkflowJobBlock(e2eWorkflow, 'windows-contract-scenarios');
  assert.ok(
    windowsContractBlock.includes(
      "needs.detect-relevant-changes.outputs.windows_contract_scenarios == 'true'"
    ),
    'windows-contract-scenarios should run only for contract-scenario relevant changes'
  );
  assert.ok(
    windowsContractBlock.includes("OPENPATH_CONTRACT_REAL_FIREWALL: '1'"),
    'only the lab job may arm the real-firewall guard for the live contract rung'
  );
  assert.ok(
    windowsContractBlock.includes('acquire-shared-windows-runner-lock.ps1') &&
      windowsContractBlock.includes('release-shared-windows-runner-lock.ps1') &&
      windowsContractBlock.includes('reset-self-hosted-windows-runner.ps1'),
    'windows-contract-scenarios must follow the shared-runner lock/reset pattern'
  );
  assert.ok(
    windowsContractBlock.includes('runs-on: [self-hosted, Windows, X64, proxmox, openpath]'),
    'windows-contract-scenarios should run on the pinned OpenPath self-hosted Windows runner'
  );
  assert.ok(
    windowsContractBlock.includes('run-windows-contract-scenarios.ps1'),
    'windows-contract-scenarios should invoke the guarded live contract-scenario harness'
  );
  assert.ok(
    windowsContractBlock.includes('actions/upload-artifact@v7') &&
      windowsContractBlock.includes('tests/e2e/artifacts/windows-contract-scenarios'),
    'windows-contract-scenarios should upload live contract-scenario evidence artifacts'
  );
  const windowsContractRunStep = windowsContractBlock
    .split(/\n {6}- name: /)
    .find((step) => step.startsWith('Run Windows contract scenarios'));
  assert.ok(
    windowsContractRunStep,
    'windows-contract-scenarios should have a Run Windows contract scenarios step'
  );
  assert.ok(
    !windowsContractRunStep.includes('continue-on-error'),
    'windows-contract-scenarios test step must not swallow failures with continue-on-error'
  );
  assert.ok(
    e2eWorkflow.includes('needs.windows-contract-scenarios.result') &&
      e2eWorkflow.includes('Windows Contract Scenarios'),
    'E2E summary should report and gate the Windows contract-scenarios lab lane'
  );

  assert.ok(
    windowsStudentPolicyBlock.includes('name: Prepare self-hosted Windows runner state') &&
      windowsStudentPolicyBlock.includes('name: Restore self-hosted Windows runner state') &&
      windowsStudentPolicyBlock.includes('tests/e2e/ci/reset-self-hosted-windows-runner.ps1'),
    'windows-student-policy should reset persistent self-hosted Windows state before and after the Selenium flow'
  );
  assert.ok(
    windowsStudentPolicyBlock.indexOf('name: Restore self-hosted Windows runner state') <
      windowsStudentPolicyBlock.indexOf('name: Upload Windows student-policy diagnostics'),
    'windows-student-policy should restore external DNS before uploading diagnostics artifacts'
  );
  assert.ok(
    !e2eWorkflow.includes('runs-on: windows-2022'),
    'e2e-tests.yml should stop using hosted windows-2022 runners for Windows lanes'
  );
  assert.ok(
    e2eWorkflow.includes('SKIPPED'),
    'E2E summary should report skipped lanes explicitly instead of printing them as failures'
  );
  assert.ok(
    e2eWorkflow.includes('Windows Captive Portal Navigation') &&
      e2eWorkflow.includes('needs.windows-captive-portal-navigation.result'),
    'E2E summary should report and gate the Windows captive-portal lane'
  );
  assert.ok(
    e2eWorkflow.includes('needs.detect-relevant-changes.result'),
    'E2E summary should fail if changed-path detection fails before lane gating'
  );
});

test('E2E push diff base recovers coverage from the last successful main push run', () => {
  const e2eWorkflow = readText('.github/workflows/e2e-tests.yml');
  const detectBlock = extractWorkflowJobBlock(e2eWorkflow, 'detect-relevant-changes');

  assert.match(
    detectBlock,
    /permissions:\n\s+actions: read\n\s+contents: read/,
    'push run-history lookup needs actions: read while checkout keeps contents: read'
  );
  assert.ok(
    detectBlock.includes('name: Resolve push diff base') &&
      detectBlock.includes("if: github.event_name == 'push'") &&
      detectBlock.includes('scripts/select-e2e-tests-diff-base.mjs') &&
      detectBlock.includes('--head-sha "${{ github.sha }}"') &&
      detectBlock.includes('--repo "${{ github.repository }}"') &&
      detectBlock.includes('--output "$GITHUB_OUTPUT"'),
    'push lane selection should resolve the diff base from the workflow run history before reading changed paths'
  );
  assert.ok(
    detectBlock.includes('PUSH_DIFF_BASE_SHA: ${{ steps.diff-base.outputs.base_sha }}') &&
      detectBlock.includes('PUSH_DIFF_BASE_REASON: ${{ steps.diff-base.outputs.base_reason }}'),
    'changed-path detection should consume the resolved diff base and its reason'
  );
  for (const workflowFile of [
    '.github/workflows/e2e-tests.yml',
    '.github/workflows/ci.yml',
    '.github/workflows/installer-contracts.yml',
  ]) {
    assert.ok(
      !readText(workflowFile).includes('github.event.before'),
      `${workflowFile} must not fall back to the previous push SHA, which drops coverage after failed runs`
    );
  }
  assert.ok(
    detectBlock.includes('node scripts/select-ci-lanes.mjs') &&
      detectBlock.includes('--workflow e2e-tests') &&
      detectBlock.includes('--event "$EVENT_NAME"') &&
      detectBlock.includes('--pr-base-sha "$PR_BASE_SHA"') &&
      detectBlock.includes('--pr-head-sha "$PR_HEAD_SHA"'),
    'push, pull_request and workflow_dispatch routing should be decided by the selector'
  );
  assert.ok(
    !detectBlock.includes('grep -Eq'),
    'the E2E detect job should not keep inline lane rules after moving to the selector'
  );
  assertMainPushWithoutPathFilter(
    e2eWorkflow,
    'e2e-tests.yml',
    'E2E should run on every main push, including pushes that change the diff-base resolver'
  );
});

test('Firefox runtime extension changes exercise platform readiness gates before release evidence', () => {
  const e2eWorkflow = readText('.github/workflows/e2e-tests.yml');
  const linuxStudentPolicyBlock = extractWorkflowJobBlock(e2eWorkflow, 'linux-student-policy');
  const windowsStudentPolicyBlock = extractWorkflowJobBlock(e2eWorkflow, 'windows-student-policy');

  assert.ok(
    linuxStudentPolicyBlock.includes('run-linux-student-flow.sh'),
    'Linux student-policy workflow should continue using the runner that gates Selenium on DNS and Firefox readiness'
  );
  assert.ok(
    windowsStudentPolicyBlock.includes('run-windows-student-flow.ps1'),
    'Windows student-policy workflow should continue using the runner that gates Selenium on Acrylic and Firefox readiness'
  );
});

test('release artifact workflows wait for same-commit quality evidence before publishing', () => {
  const prereleaseWorkflow = readText('.github/workflows/prerelease-deb.yml');
  const scriptsReleaseWorkflow = readText('.github/workflows/release-scripts.yml');
  const extensionReleaseWorkflow = readText('.github/workflows/release-extension.yml');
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

  assert.ok(
    prereleaseWorkflow.includes('release-quality-gate:'),
    'prerelease-deb.yml should define a dedicated release quality gate job'
  );
  assert.ok(
    prereleaseWorkflow.includes(
      'echo "prerelease_sha=${{ github.event.workflow_run.head_sha }}"'
    ) && prereleaseWorkflow.includes('--sha "${{ needs.ci-success.outputs.prerelease_sha }}"'),
    'prerelease-deb.yml should gate the resolved prerelease SHA while preserving the workflow_run CI head SHA'
  );
  assert.ok(
    prereleaseWorkflow.includes('--require "CI::CI Success"') &&
      prereleaseWorkflow.includes('--require "E2E Tests::E2E Summary"') &&
      prereleaseWorkflow.includes('--require "Installer Contracts::Installer Contracts Success"'),
    'prerelease-deb.yml should require CI, E2E, and installer contract summary jobs before publishing'
  );
  assert.ok(
    prereleaseWorkflow.includes('needs: [ci-success, release-quality-gate]'),
    'prerelease package build should wait for the same-SHA release quality gate so red E2E cannot produce package artifacts'
  );
  assert.ok(
    prereleaseWorkflow.includes('needs: [build-prerelease, release-quality-gate]'),
    'prerelease publish should remain blocked on both the package build and the same-SHA release quality gate'
  );
  assert.ok(
    prereleaseWorkflow.includes('ref: ${{ needs.ci-success.outputs.prerelease_sha }}'),
    'prerelease build should checkout the exact resolved commit that passed the gate'
  );

  for (const [relativePath, workflow] of [
    ['.github/workflows/release-scripts.yml', scriptsReleaseWorkflow],
    ['.github/workflows/release-extension.yml', extensionReleaseWorkflow],
  ]) {
    assert.ok(
      workflow.includes('actions: read'),
      `${relativePath} should grant read access to Actions metadata for the quality gate`
    );
    assert.ok(
      workflow.includes('node scripts/require-release-quality-gate.mjs') &&
        workflow.includes('--sha "${{ github.sha }}"') &&
        workflow.includes('--require "CI::CI Success"') &&
        workflow.includes('--require "E2E Tests::E2E Summary"'),
      `${relativePath} should wait for same-SHA CI and E2E summary jobs before publishing`
    );
    assert.ok(
      workflow.indexOf('node scripts/require-release-quality-gate.mjs') <
        workflow.indexOf('name: Create and push tag'),
      `${relativePath} should run the quality gate before creating a tag`
    );
    assert.ok(
      workflow.indexOf('name: Create and push tag') <
        workflow.indexOf('uses: softprops/action-gh-release@v3'),
      `${relativePath} should create the tag only after local package validation and before publishing the GitHub release`
    );
  }

  assert.ok(
    scriptsReleaseWorkflow.includes('--require "Installer Contracts::Installer Contracts Success"'),
    'release-scripts.yml should require installer contract evidence before publishing installer artifacts'
  );
  assert.ok(
    !scriptsReleaseWorkflow.includes('npm run test:installer:contracts'),
    'release-scripts.yml should not duplicate installer contract execution after requiring same-SHA installer evidence'
  );
  assert.ok(
    extensionReleaseWorkflow.includes('npm test --workspace=@openpath/firefox-extension'),
    'release-extension.yml should run the Firefox extension tests in the release job before publishing'
  );
});

test('release train cancels itself when a same-SHA quality requirement fails', () => {
  const workflow = readText('.github/workflows/release-scripts.yml');
  const watchJob = extractWorkflowJobBlock(workflow, 'quality-watch');
  const releaseJob = extractWorkflowJobBlock(workflow, 'release');

  assert.ok(
    !/^ {4}needs:/m.test(watchJob),
    'quality-watch should start with the release run instead of waiting for another job'
  );
  assert.ok(
    watchJob.includes('runs-on: ubuntu-latest'),
    'quality-watch should run on a GitHub-hosted Linux runner'
  );
  assert.match(
    watchJob,
    /permissions:\n\s+actions: write/,
    'quality-watch needs actions: write in its own job permissions so it can cancel its run'
  );
  assert.ok(
    watchJob.includes('node scripts/require-release-quality-gate.mjs') &&
      watchJob.includes('--mode watch'),
    'quality-watch should run the release quality gate in watch mode'
  );
  for (const requirement of [
    'CI::CI Success',
    'E2E Tests::E2E Summary',
    'Installer Contracts::Installer Contracts Success',
  ]) {
    assert.ok(
      releaseJob.includes(`--require "${requirement}"`),
      `the release job should keep requiring ${requirement}`
    );
    assert.ok(
      watchJob.includes(`--require "${requirement}"`),
      `quality-watch should require the same ${requirement} pair as the release job`
    );
  }
  const failureBranchStart = watchJob.indexOf('if [ "$status" -eq 2 ]; then');
  const timeoutBranchStart = watchJob.indexOf('if [ "$status" -eq 3 ]; then');
  const failureBranch = watchJob.slice(failureBranchStart, timeoutBranchStart);
  assert.equal(
    watchJob.split('gh run cancel').length - 1,
    1,
    'quality-watch should call gh run cancel exactly once'
  );
  assert.ok(
    failureBranchStart !== -1 && failureBranch.includes('gh run cancel "${{ github.run_id }}"'),
    'quality-watch should cancel the run only inside the exit-code-2 branch'
  );
  assert.ok(
    /if \[ "\$status" -eq 3 \]; then[\s\S]*?exit 0/.test(watchJob),
    'quality-watch should exit clean on timeout so the release job keeps owning the wait'
  );
  assert.match(
    workflow,
    /^permissions:\n {2}actions: read\n {2}contents: write/m,
    'the workflow-level permissions should stay read-only for Actions metadata'
  );
});

test('the release-scripts train publishes on push; standalone publishers stay manual-only', () => {
  const prereleaseWorkflow = readText('.github/workflows/prerelease-deb.yml');
  const scriptsReleaseWorkflow = readText('.github/workflows/release-scripts.yml');
  const extensionReleaseWorkflow = readText('.github/workflows/release-extension.yml');
  const templateJob = extractWorkflowJobBlock(scriptsReleaseWorkflow, 'windows-offline-template');
  const finalJobBlock = (workflowText, jobId) => {
    const start = workflowText.indexOf(`  ${jobId}:\n`);
    assert.notEqual(start, -1, `workflow should define a ${jobId} job block`);
    return workflowText.slice(start);
  };
  const prereleasePublishJob = finalJobBlock(prereleaseWorkflow, 'publish-prerelease');
  const extensionReleaseJob = finalJobBlock(extensionReleaseWorkflow, 'release');
  const manualOnlyCondition = /github\.event_name\s*==\s*'workflow_dispatch'/;

  assert.ok(
    !manualOnlyCondition.test(templateJob),
    'the Windows offline template job must continue running on push so the real EXE E2E remains automatic'
  );
  // Every main SHA must get its exact-SHA v2 contract without an operator
  // dispatch, or ClassroomPath release candidates for that SHA cannot resolve.
  for (const jobId of [
    'release',
    'release-scripts-success',
    'promotion-state',
    'build-prerelease-deb',
    'publish-prerelease',
    'promotion-contract',
    'dispatch-wedu-lab',
  ]) {
    const jobBlock = extractWorkflowJobBlock(scriptsReleaseWorkflow, jobId);
    const ifLine = jobBlock.split('\n').find((line) => /^ {4}if:/.test(line)) ?? '';
    assert.ok(
      !manualOnlyCondition.test(ifLine),
      `release-scripts ${jobId} must also run on main push, not only on workflow_dispatch`
    );
  }
  for (const [jobName, jobBlock] of [
    ['prerelease deb publish', prereleasePublishJob],
    ['Firefox extension release', extensionReleaseJob],
  ]) {
    assert.ok(
      manualOnlyCondition.test(jobBlock),
      `${jobName} should publish only from an explicit workflow_dispatch run`
    );
  }
});

test('release train publishes APT, v2 and WEDU only after the canonical Windows proof', () => {
  const releaseWorkflow = readText('.github/workflows/release-scripts.yml');
  const prereleaseWorkflow = readText('.github/workflows/prerelease-deb.yml');
  const promotionStateJob = extractWorkflowJobBlock(releaseWorkflow, 'promotion-state');
  const buildDebJob = extractWorkflowJobBlock(releaseWorkflow, 'build-prerelease-deb');
  const publishPrereleaseJob = extractWorkflowJobBlock(releaseWorkflow, 'publish-prerelease');
  const promotionContractJob = extractWorkflowJobBlock(releaseWorkflow, 'promotion-contract');
  const weduDispatchJob = extractWorkflowJobBlock(releaseWorkflow, 'dispatch-wedu-lab');

  assert.ok(
    releaseWorkflow.includes('group: release-scripts-${{ github.sha }}') &&
      releaseWorkflow.includes(
        "cancel-in-progress: ${{ github.event_name == 'workflow_dispatch' }}"
      ),
    'a dispatch should cancel the in-flight push run of the same SHA while push runs never cancel anything'
  );
  assert.ok(
    promotionStateJob.includes('needs: [release, release-scripts-success]') &&
      promotionStateJob.includes("needs.release-scripts-success.result == 'success'"),
    'the promotion state guard must run only after the canonical release summary job'
  );
  assert.ok(
    buildDebJob.includes('needs: promotion-state') &&
      buildDebJob.includes("needs.promotion-state.outputs.v2_exists == 'false'"),
    'the release train should skip APT republication when the exact-SHA v2 contract already exists'
  );
  assert.ok(
    publishPrereleaseJob.includes('name: Publish Prerelease to APT Repository') &&
      publishPrereleaseJob.includes('uses: ./.github/workflows/reusable-deb-publish.yml'),
    'the in-run APT publish must keep the canonical check-run name and reusable publisher'
  );
  assert.ok(
    promotionContractJob.includes('needs: [publish-prerelease]') &&
      promotionContractJob.includes('uses: ./.github/workflows/publish-promotion-contract.yml') &&
      promotionContractJob.includes('openpath_sha: ${{ github.sha }}'),
    'the v2 contract should follow the in-run APT publish for the same exact SHA'
  );
  assert.ok(
    weduDispatchJob.includes('--ref "$TAG"') &&
      weduDispatchJob.includes('wedu-captive-portal-lab.yml') &&
      weduDispatchJob.includes("needs.promotion-state.outputs.wedu_green == 'false'"),
    'WEDU should be dispatched on the immutable release tag only when no green WEDU evidence exists'
  );
  for (const workflow of [releaseWorkflow, prereleaseWorkflow]) {
    assert.ok(
      workflow.includes('uses: ./.github/actions/build-prerelease-deb'),
      'release and prerelease lanes should share the same prerelease Debian composite action'
    );
  }
});

test('release scripts workflow runs the release train for every main push', () => {
  const scriptsReleaseWorkflow = readText('.github/workflows/release-scripts.yml');
  const onBlock = scriptsReleaseWorkflow.slice(
    scriptsReleaseWorkflow.indexOf('on:\n'),
    scriptsReleaseWorkflow.indexOf('\npermissions:')
  );

  assert.match(
    onBlock,
    /push:\n {4}branches: \[main\]\n {2}workflow_dispatch:/,
    'release-scripts.yml should run on every main push so each pinnable SHA gets an exact v2 contract'
  );
  assert.doesNotMatch(
    onBlock,
    /paths(-ignore)?:/,
    'a push path filter would leave main SHAs without a v2 contract that ClassroomPath cannot pin'
  );
});

test('personalized HTTP evidence is validated before upload even after lane failure', () => {
  const workflow = readText('.github/workflows/release-scripts.yml');
  const job = extractWorkflowJobBlock(workflow, 'windows-personalized-http-e2e');
  const validateStart = job.indexOf('- name: Validate personalized HTTP-to-EXE E2E evidence');
  const uploadStart = job.indexOf('- name: Upload personalized HTTP-to-EXE E2E evidence');
  assert.ok(validateStart >= 0, 'the personalized HTTP job should validate its evidence');
  assert.ok(uploadStart > validateStart, 'evidence validation must run before artifact upload');

  const validateStep = job.slice(validateStart, uploadStart);
  assert.match(validateStep, /id: validate-personalized-evidence/);
  assert.match(validateStep, /if: always\(\)/);
  assert.match(validateStep, /windows-personalized-offline-installer-evidence\.json/);
  assert.match(
    validateStep,
    /node scripts\/validate-windows-personalized-offline-installer-evidence\.mjs/,
    'the job should run the standalone evidence validator'
  );

  const candidateStart = job.indexOf('- name: Upload exact HTTP-generated candidate', uploadStart);
  assert.ok(
    candidateStart > uploadStart,
    'the evidence upload should stay before the candidate upload'
  );
  const uploadStep = job.slice(uploadStart, candidateStart);
  assert.match(
    uploadStep,
    /if: always\(\) && steps\.validate-personalized-evidence\.outcome == 'success'/,
    'invalid evidence must not be uploaded even when the lane failed'
  );
});

test('E2E release evidence is not cancelled by newer pushes on the same branch', () => {
  const e2eWorkflow = readText('.github/workflows/e2e-tests.yml');

  assert.ok(
    e2eWorkflow.includes('cancel-in-progress: false'),
    'e2e-tests.yml should preserve in-flight same-SHA release evidence instead of cancelling it on the next push'
  );
});

test('CI cancels superseded runs of the same ref but isolates manual dispatches', () => {
  const ciWorkflow = readText('.github/workflows/ci.yml');
  const concurrency = ciWorkflow.match(/^concurrency:\n((?: {2}.*\n)+)/m)?.[1];

  assert.ok(concurrency, 'ci.yml should declare a workflow-level concurrency group');
  assert.ok(
    concurrency.includes(
      "group: ci-${{ github.event_name == 'workflow_dispatch' && github.run_id || github.ref }}"
    ),
    'ci.yml should group pushes and pull requests by ref and give each manual dispatch its own group'
  );
  assert.match(
    concurrency,
    /^ {2}cancel-in-progress: true$/m,
    'a newer push should free the self-hosted Windows runner from the superseded CI run'
  );
});

test('release scripts workflow builds the offline NSIS template on a pinned Windows runner', () => {
  const releaseWorkflow = readText('.github/workflows/release-scripts.yml');
  const templateJob = extractWorkflowJobBlock(releaseWorkflow, 'windows-offline-template');

  for (const required of [
    'runs-on: windows-2025',
    'joncloud/makensis-action@v4',
    'choco install nsis --version=3.10',
    'nsis-hashes.json',
    'scripts/verify-nsis.ps1',
    'scripts/build-payload-manifest.mjs',
    'OpenPath-Windows-Setup-Template.exe',
  ]) {
    assert.ok(
      templateJob.includes(required),
      `windows-offline-template job should include ${required}`
    );
  }

  assert.ok(
    /supply-chain/i.test(templateJob),
    'windows-offline-template job should annotate NSIS hash mismatches as supply-chain violations'
  );
  assert.doesNotMatch(
    templateJob,
    /^\s+nsis-version:/m,
    'windows-offline-template should not pass the unsupported nsis-version action input'
  );
});

test('release scripts workflow publishes template assets while retaining the Windows zip', () => {
  const releaseWorkflow = readText('.github/workflows/release-scripts.yml');
  const filesMatch = releaseWorkflow.match(/files: \|\n([\s\S]*?)(?=\n {6}- |\n {2}[a-z])/);
  assert.ok(filesMatch, 'release-scripts.yml should declare release asset files');

  const assets = filesMatch[1];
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
  const releaseWorkflow = readText('.github/workflows/release-scripts.yml');
  const tagStart = releaseWorkflow.indexOf('      - name: Create and push tag');
  const releaseStart = releaseWorkflow.indexOf('      - name: Create GitHub Release', tagStart);
  assert.notEqual(tagStart, -1, 'release-scripts.yml should define the tag publication step');
  assert.notEqual(releaseStart, -1, 'release-scripts.yml should define the GitHub Release step');

  const tagBlock = releaseWorkflow.slice(tagStart, releaseStart);
  assert.doesNotMatch(tagBlock, /continue-on-error:\s*true/);
  assert.doesNotMatch(tagBlock, /\|\|\s*echo/);
  for (const required of [
    'git rev-parse',
    'refs/tags/${{ steps.vars.outputs.tag }}',
    'push origin',
    'different target',
  ]) {
    assert.ok(tagBlock.includes(required), `tag publication should include ${required}`);
  }
});

test('release-scripts tag push bypasses local hooks only in automation', () => {
  const releaseWorkflow = readText('.github/workflows/release-scripts.yml');
  const tagStart = releaseWorkflow.indexOf('      - name: Create and push tag');
  const releaseStart = releaseWorkflow.indexOf('      - name: Create GitHub Release', tagStart);
  const tagBlock = releaseWorkflow.slice(tagStart, releaseStart);

  assert.match(
    tagBlock,
    /git -c core\.hooksPath=\/dev\/null push origin "refs\/tags\/\$TAG"/,
    'automation tag pushes should not recursively invoke the repository pre-push hook'
  );
});

test('release-scripts verifies existing GitHub Release assets before idempotent success', () => {
  const releaseWorkflow = readText('.github/workflows/release-scripts.yml');

  for (const required of [
    'api.github.com/repos/$GITHUB_REPOSITORY/releases/tags/$TAG',
    'gh release download',
    'scripts/verify-openpath-release-assets.mjs verify-existing-release',
    'release_exists',
    "if: steps.existing-release.outputs.release_exists != 'true'",
  ]) {
    assert.ok(
      releaseWorkflow.includes(required),
      `release-scripts.yml should include ${required} for existing release verification`
    );
  }
});

test('promotion contract workflow uses canonical fingerprints and only publishes physically verified exact-SHA artifacts', () => {
  const workflow = readText('.github/workflows/publish-promotion-contract.yml');

  for (const required of [
    'workflow_dispatch:',
    'workflow_call:',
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
    'actions/checkout@v6',
    'fetch-depth: 0',
    'openpath-release-inputs.mjs',
    'changed_components',
    'physical',
  ]) {
    assert.ok(workflow.includes(required), `promotion workflow should include ${required}`);
  }

  for (const forbidden of [
    'latest.json',
    'current.json',
    'main.json',
    'makensis',
    'dpkg-deb --build',
    'tar -czf',
    'continue-on-error: true',
  ]) {
    assert.ok(!workflow.includes(forbidden), `promotion workflow must not include ${forbidden}`);
  }

  assert.ok(
    workflow.indexOf('verify-linux-apt') < workflow.indexOf('publish-v2'),
    'Linux physical verification must precede contract publication'
  );
  assert.ok(
    workflow.indexOf('verify-windows-release') < workflow.indexOf('publish-v2'),
    'Windows physical verification must precede contract publication'
  );
});

test('promotion contract publication requires the canonical same-SHA Windows release proof', () => {
  const promotionWorkflow = readText('.github/workflows/publish-promotion-contract.yml');
  const releaseWorkflow = readText('.github/workflows/release-scripts.yml');
  const releaseChecklist = readText('.github/RELEASE_CHECKLIST.md');
  const releaseJob = extractWorkflowJobBlock(releaseWorkflow, 'release');
  const successJobStart = releaseWorkflow.indexOf('  release-scripts-success:\n');
  assert.notEqual(successJobStart, -1, 'workflow should define a release-scripts-success job');
  const successJob = releaseWorkflow.slice(successJobStart);

  assert.ok(
    promotionWorkflow.includes('--require "Release Installation Scripts::Release Scripts Success"'),
    'promotion publication must require the canonical release workflow summary for the exact target SHA'
  );
  assert.ok(successJob.includes('name: Release Scripts Success'));
  for (const requiredJob of [
    'windows-offline-template',
    'policy-converter-contrast',
    'windows-personalized-http-e2e',
    'release',
  ]) {
    assert.ok(
      successJob.includes(requiredJob),
      `the canonical release summary must depend on ${requiredJob}`
    );
  }
  assert.match(
    releaseWorkflow,
    /release-scripts-success:\n[\s\S]*?if: \$\{\{ always\(\) \}\}[\s\S]*?needs\.windows-offline-template\.result \}\}" != "success"[\s\S]*?needs\.policy-converter-contrast\.result \}\}" != "success"[\s\S]*?needs\.windows-personalized-http-e2e\.result \}\}" != "success"[\s\S]*?needs\.release\.result \}\}" != "success"/,
    'the canonical release summary must fail closed unless every required same-run result succeeded'
  );
  for (const requiredJob of [
    'windows-offline-template',
    'policy-converter-contrast',
    'windows-personalized-http-e2e',
    'windows-desktop-survival',
  ]) {
    assert.ok(releaseJob.includes(requiredJob), `release publication must wait for ${requiredJob}`);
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
  const workflow = readText('.github/workflows/publish-promotion-contract.yml');
  const jobs = workflow.slice(workflow.indexOf('jobs:\n') + 'jobs:\n'.length);
  const publishJob = jobs.match(/^ {2}publish:\n[\s\S]*$/m)?.[0];
  assert.ok(publishJob, 'workflow should define a publish job block');
  const jobEnvStart = publishJob.indexOf('\n    env:\n');
  const stepsStart = publishJob.indexOf('\n    steps:\n');

  assert.ok(jobEnvStart >= 0 && stepsStart > jobEnvStart, 'publish job should define an env block');
  assert.doesNotMatch(
    publishJob.slice(jobEnvStart, stepsStart),
    /runner\.temp/,
    'runner context is unavailable in jobs.<job_id>.env'
  );
  assert.match(
    workflow,
    /- name: Calculate canonical component fingerprints[\s\S]*?\n {8}env:\n {10}PREPARATION_PATH: \$\{\{ runner\.temp \}\}/,
    'preparation path should use runner.temp in step scope'
  );
  assert.match(
    workflow,
    /- name: Verify changed Linux artifact physically[\s\S]*?\n {8}env:\n {10}EVIDENCE_ROOT: \$\{\{ runner\.temp \}\}/,
    'evidence path should use runner.temp in step scope'
  );
});

test('canonical release input definitions are referenced by the promotion workflow and cover producer roots', () => {
  const workflow = readText('.github/workflows/publish-promotion-contract.yml');
  const releaseWorkflow = readText('.github/workflows/release-scripts.yml');

  assert.ok(
    workflow.includes('scripts/openpath-release-inputs.mjs'),
    'promotion workflow should use the canonical release-input module'
  );
  for (const component of Object.keys(RELEASE_INPUT_DEFINITIONS)) {
    assert.ok(workflow.includes(component), `promotion workflow should name ${component}`);
  }
  assert.doesNotMatch(
    releaseWorkflow.slice(0, releaseWorkflow.indexOf('\npermissions:')),
    /paths(-ignore)?:/,
    'release-scripts.yml should stay triggered by every main push, covering every canonical producer root'
  );
});

test('Windows profileless PowerShell evidence is mandatory and source-bound', () => {
  const workflow = readText('.github/workflows/e2e-tests.yml');
  assert.ok(
    workflow.includes('node scripts/select-ci-lanes.mjs'),
    'Windows security harness routing should live in the lane selector'
  );
  assert.match(workflow, /Require profileless PowerShell installation evidence/);
  assert.match(workflow, /windows-profileless-powershell-install-evidence\.json/);
  assert.match(workflow, /sourceCommitSha[\s\S]*github\.sha/);
  assert.match(workflow, /installerSha256/);
});

test('APT publisher retries a transient GitHub Pages deploy failure once', () => {
  const workflow = readText('.github/workflows/reusable-deb-publish.yml');
  const firstStart = workflow.indexOf('- name: Deploy to GitHub Pages\n');
  const retryStart = workflow.indexOf(
    '- name: Retry GitHub Pages deploy after a transient failure'
  );
  const syncStart = workflow.indexOf('- name: Sync deployed Pages source back to gh-pages');
  assert.ok(
    firstStart !== -1 && retryStart > firstStart && syncStart > retryStart,
    'the Pages deploy must be followed by a single retry before the gh-pages sync'
  );
  const firstAttempt = workflow.slice(firstStart, retryStart);
  const retry = workflow.slice(retryStart, syncStart);
  // "Deployment failed, try again later." is transient, and a run-level rerun cannot
  // recover it (duplicate github-pages artifact), so the retry must live in the job.
  assert.match(
    firstAttempt,
    /id: deployment\n\s+continue-on-error: true\n\s+uses: actions\/deploy-pages@v4/
  );
  assert.match(retry, /if: steps\.deployment\.outcome == 'failure'/);
  assert.match(
    firstAttempt,
    /- name: Wait before retrying the GitHub Pages deploy\n\s+if: steps\.deployment\.outcome == 'failure'\n\s+run: sleep 60/
  );
  assert.match(retry, /uses: actions\/deploy-pages@v4/);
  assert.doesNotMatch(retry, /continue-on-error/, 'a second failure must fail the job');
});

test('the self-hosted Windows Pester lane runs on every main push without holding the runner', () => {
  const workflow = readText('.github/workflows/windows-runner-pester.yml');
  const onBlock = workflow.slice(workflow.indexOf('\non:\n'), workflow.indexOf('\npermissions:\n'));
  const concurrency = workflow.match(/^concurrency:\n((?: {2}.*\n)+)/m)?.[1];
  const detectBlock = extractWorkflowJobBlock(workflow, 'detect-relevant-changes');
  const pesterBlock = extractWorkflowJobBlock(workflow, 'test-windows');

  assert.match(workflow, /^name: Windows Runner Pester$/m);
  assert.match(onBlock, /\n {2}push:\n {4}branches: \[main\]\n/);
  assert.match(onBlock, /\n {2}workflow_dispatch:/);
  assert.ok(!onBlock.includes('paths:'), 'change detection selects the lane, not on.push.paths');
  assert.ok(
    !onBlock.includes('pull_request'),
    'pull request code should not reach the persistent runner through this lane'
  );
  assert.match(
    concurrency ?? '',
    /group: windows-runner-pester-\$\{\{ github\.event_name == 'workflow_dispatch' && github\.run_id \|\| github\.ref \}\}/,
    'a newer push should supersede the previous run and manual dispatches should be isolated'
  );
  assert.match(concurrency ?? '', /cancel-in-progress: true/);
  assert.ok(
    detectBlock.includes('--workflow windows-runner-pester.yml'),
    'the diff base should be the last successful run of this workflow, so a cancelled or red run stays covered'
  );
  assert.ok(
    detectBlock.includes('node scripts/select-ci-lanes.mjs') &&
      detectBlock.includes('--workflow ci') &&
      detectBlock.includes('windows_bound: ${{ steps.filter.outputs.windows_bound }}'),
    'the lane should reuse the windows_bound rules that ci.yml uses'
  );
  assert.match(
    pesterBlock,
    /fail-fast: false\n(?: {6}#.*\n)* {6}max-parallel: 1\n/,
    'only one shard may queue at a time so the E2E jobs can take the runner between shards'
  );
  assert.ok(
    pesterBlock.includes('name: Windows Agent Tests (Pester, shard ${{ matrix.shard }}/6)'),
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
    const workflowText = readText(`.github/workflows/${fileName}`);
    const jobsIndex = workflowText.indexOf('\njobs:\n');
    if (jobsIndex === -1) {
      continue;
    }
    const jobsSection = workflowText.slice(jobsIndex + '\njobs:\n'.length);
    const jobIds = [...jobsSection.matchAll(/^ {2}([a-zA-Z0-9_-]+):\s*$/gm)].map(
      (match) => match[1]
    );

    for (const jobId of jobIds) {
      const jobBlock = extractWorkflowJobBlock(workflowText, jobId);
      if (!jobBlock.includes('tests/e2e/ci/reset-self-hosted-windows-runner.ps1')) {
        continue;
      }
      checkedJobs.push(`${fileName}:${jobId}`);

      const acquireIndex = jobBlock.indexOf('tests/e2e/ci/acquire-shared-windows-runner-lock.ps1');
      const prepareIndex = jobBlock.indexOf('name: Prepare self-hosted Windows runner state');
      const restoreIndex = jobBlock.indexOf('name: Restore self-hosted Windows runner state');
      const releaseIndex = jobBlock.indexOf('tests/e2e/ci/release-shared-windows-runner-lock.ps1');

      assert.ok(
        acquireIndex !== -1 && prepareIndex !== -1 && acquireIndex < prepareIndex,
        `${fileName}:${jobId} must acquire the shared Windows runner lock before resetting the runner`
      );
      assert.match(
        jobBlock,
        /name: Acquire shared Windows runner lock\n\s+id: acquire-runner-lock\b/,
        `${fileName}:${jobId} must tag the lock acquisition step with id: acquire-runner-lock`
      );
      assert.ok(
        restoreIndex !== -1 && releaseIndex !== -1 && restoreIndex < releaseIndex,
        `${fileName}:${jobId} must release the shared Windows runner lock after restoring runner state`
      );
      assert.match(
        jobBlock,
        /name: Restore self-hosted Windows runner state\n\s+if: always\(\) && steps\.acquire-runner-lock\.outcome == 'success'/,
        `${fileName}:${jobId} must only run the teardown reset if it actually acquired the shared runner lock`
      );
      assert.match(
        jobBlock,
        /name: Release shared Windows runner lock\n\s+if: always\(\)/,
        `${fileName}:${jobId} must always attempt to release its own shared runner lock`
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
