// Phase 8: contract for the native host signing channel.
//
// The workflow source is read as text (see docs/contract-tests.md for the guide): the signing
// channel is user-gated (code-signing environment secret + variables) and this
// suite proves the workflow can only run on main, only on GitHub-hosted
// runners, never on pull requests, only through the commit-pinned SignPath
// action, and only after searching for an already-signed source hash. The
// native host assembly metadata is pinned here too because the SignPath
// artifact configuration enforces the product name and version.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import {
  assertNoYamlValueMatches,
  collectYamlScalars,
  getAllSteps,
  getJob,
  getRunsOn,
  getStepRuns,
  getTriggers,
  getUsedActions,
  hasTrigger,
  readWorkflow,
  requireStep,
} from './helpers/workflow-yaml.mjs';
import { readText } from './support.mjs';

const WORKFLOW = '.github/workflows/native-host-signing.yml';
const ACTION_PIN =
  'signpath/github-action-submit-signing-request@f6d04783b4569d051e0c80105fe66e82819d0092';

function scalarValues(workflow) {
  return collectYamlScalars(workflow).map((scalar) => scalar.value);
}

test('signing workflow only runs on main, on hosted runners, with the code-signing environment', () => {
  const workflow = readWorkflow(WORKFLOW);
  const signing = getJob(workflow, 'signing', WORKFLOW);

  assert.deepEqual(getTriggers(workflow).push?.branches, ['main']);
  assert.equal(hasTrigger(workflow, 'pull_request'), false);
  assertNoYamlValueMatches(
    workflow,
    'self-hosted',
    'SignPath OSS requires every job to run on GitHub-hosted runners'
  );
  assert.deepEqual(getRunsOn(signing), ['windows-latest'], 'hosted Windows runner required');
  assert.equal(signing.environment, 'code-signing');
  assert.equal(
    signing.if,
    "github.repository == 'balejosg/OpenPath' && github.ref == 'refs/heads/main'",
    'the job must fail closed outside the canonical repository and main'
  );
});

test('signing workflow submits through the pinned SignPath action by artifact id', () => {
  const workflow = readWorkflow(WORKFLOW);
  const signing = getJob(workflow, 'signing', WORKFLOW);
  const usedActions = getUsedActions(workflow);
  const submitStep = requireStep(signing, 'Submit the signing request');

  assert.ok(
    usedActions.includes(ACTION_PIN),
    'the SignPath submit action must be pinned by commit SHA'
  );
  assert.ok(
    !usedActions.some((action) =>
      /^signpath\/github-action-submit-signing-request@v\d+/u.test(action)
    ),
    'a floating action tag must never be used for the signing channel'
  );
  assert.ok(
    usedActions.includes('actions/upload-artifact@v7'),
    'the artifact must be uploaded with actions/upload-artifact before submission'
  );
  assert.equal(
    submitStep.with?.['github-artifact-id'],
    '${{ steps.upload.outputs.artifact-id }}',
    'the submission must reference the uploaded artifact id'
  );
});

test('signing workflow searches for an existing signed hash before signing again', () => {
  const workflow = readWorkflow(WORKFLOW);
  const signing = getJob(workflow, 'signing', WORKFLOW);
  const values = scalarValues(workflow).join('\n');
  const stateStep = requireStep(
    signing,
    'Compute the source hash and look for an existing signed executable'
  );

  assert.ok(
    values.includes('releases/tags/native-host-signing'),
    'the rolling signing release is the durable storage for signed assets'
  );
  assert.ok(
    stateStep.run.includes('OpenPath-NativeHost-$sourceSha.exe'),
    'the existence probe must check the asset named by the current source hash'
  );
  assert.ok(stateStep.run.includes('signed_exists'), 'the probe result must gate the job steps');
  for (const stepName of [
    'Compile the native host from source',
    'Upload the unsigned artifact',
    'Submit the signing request',
    'Verify the Authenticode signature',
    'Publish the signed executable on the rolling signing release',
  ]) {
    const step = requireStep(signing, stepName);
    assert.ok(
      String(step.if ?? '').includes("steps.state.outputs.signed_exists == 'false'"),
      `${stepName} must only run when no signed asset exists`
    );
  }
  assert.ok(
    stateStep.run.includes('signing_request_id'),
    'a failed collect must be recoverable by dispatching the existing request id'
  );
});

test('signing workflow probes the release without leaving a failing native exit code', () => {
  const workflow = readWorkflow(WORKFLOW);
  const signing = getJob(workflow, 'signing', WORKFLOW);
  const stateRun = requireStep(
    signing,
    'Compute the source hash and look for an existing signed executable'
  ).run;

  // The Actions pwsh wrapper appends `exit $LASTEXITCODE`; a deliberately
  // failing native probe (a missing release) would fail the whole step without
  // any error text. The probe must be a catchable PowerShell call and the
  // script must not end with a stale failing exit code.
  assert.ok(
    stateRun.includes('Invoke-RestMethod'),
    'the existence probe must use a catchable PowerShell call, not a failing native command'
  );
  assert.ok(
    !stateRun.includes('gh api "repos/${{ github.repository }}/releases/tags/native-host-signing"'),
    'the release probe must not fail through the native gh exit code'
  );
  assert.ok(
    stateRun.includes('$LASTEXITCODE = 0'),
    'the workflow must reset a tolerated native exit code before the step ends'
  );
});

test('signing workflow skips the signature visibly when the secret is absent', () => {
  const workflow = readWorkflow(WORKFLOW);
  const signing = getJob(workflow, 'signing', WORKFLOW);
  const notice = requireStep(signing, 'Notice when the signing channel is not configured');
  const submit = requireStep(signing, 'Submit the signing request');
  const collect = requireStep(signing, 'Collect the signed artifact (bounded wait)');

  assert.ok(
    String(signing.env?.SIGNPATH_CONFIGURED ?? '').includes("secrets.SIGNPATH_API_TOKEN != ''"),
    'the workflow must detect the configured signing channel through the environment'
  );
  assert.equal(notice.if, "env.SIGNPATH_CONFIGURED == 'false'");
  assert.ok(
    notice.run.includes('::warning title=Native host signing skipped::'),
    'the skip must be visible in the run annotations'
  );
  assert.ok(String(submit.if ?? '').includes("env.SIGNPATH_CONFIGURED == 'true'"));
  assert.ok(String(collect.if ?? '').includes("env.SIGNPATH_CONFIGURED == 'true'"));
});

test('signing workflow passes the token through the environment, never through run scripts', () => {
  const workflow = readWorkflow(WORKFLOW);
  const signing = getJob(workflow, 'signing', WORKFLOW);
  const collect = requireStep(signing, 'Collect the signed artifact (bounded wait)');

  // A secret interpolated into `run:` text ends up in the generated script
  // (and potentially in a log line); the token must travel via the environment.
  for (const step of getAllSteps(workflow)) {
    if (typeof step?.run !== 'string') {
      continue;
    }
    assert.ok(
      !step.run.includes('${{ secrets.'),
      `no secret may be interpolated inside a run script (step: ${step.name})`
    );
  }

  assert.equal(
    collect.env?.SIGNPATH_API_TOKEN,
    '${{ secrets.SIGNPATH_API_TOKEN }}',
    'the secret must be exposed to the collect step through the environment'
  );
  assert.ok(
    collect.run.includes('-ApiToken $env:SIGNPATH_API_TOKEN'),
    'the collect script must read the token from the environment'
  );
  assert.equal(
    collect.env?.SIGNPATH_ORGANIZATION_ID,
    '${{ vars.SIGNPATH_ORGANIZATION_ID }}',
    'the organization id must be exposed to the collect step through the environment'
  );
  assert.ok(
    collect.run.includes('-OrganizationId $env:SIGNPATH_ORGANIZATION_ID'),
    'the collect script must read the organization id from the environment'
  );
});

test('signing workflow never interpolates inputs into run scripts and validates the request id (Phase 8c)', () => {
  const workflow = readWorkflow(WORKFLOW);
  const signing = getJob(workflow, 'signing', WORKFLOW);
  const stateStep = requireStep(
    signing,
    'Compute the source hash and look for an existing signed executable'
  );

  // Every `run:` body must stay free of workflow-level interpolation, so a
  // dispatched input can never reshape the generated script; the run bodies
  // are discovered structurally instead of trusting the one known step.
  const runBlocks = getStepRuns(workflow);

  assert.ok(runBlocks.length >= 5, 'every workflow run block must be discovered');
  for (const block of runBlocks) {
    assert.ok(
      !block.includes('${{ inputs.'),
      'an input must never be interpolated into a run script'
    );
    assert.ok(
      !block.includes('${{ secrets.'),
      'a secret must never be interpolated into a run script'
    );
  }

  assert.equal(
    stateStep.env?.REQUEST_ID_INPUT,
    '${{ inputs.signing_request_id }}',
    'the collect-only input must travel through the environment'
  );
  assert.ok(
    stateStep.run.includes('$requestId = [string]$env:REQUEST_ID_INPUT'),
    'the script must read the request id from the environment'
  );
  assert.match(
    stateStep.run,
    /\[0-9a-fA-F\]\{8\}-\[0-9a-fA-F\]\{4\}-\[0-9a-fA-F\]\{4\}-\[0-9a-fA-F\]\{4\}-\[0-9a-fA-F\]\{12\}/u,
    'the request id format must be validated before use'
  );
});

test('signing workflow installs the SignPath PowerShell module at one pinned version', () => {
  const workflow = readWorkflow(WORKFLOW);
  const runBlocks = getStepRuns(workflow);
  const values = scalarValues(workflow).join('\n');

  assert.ok(
    runBlocks.some((run) =>
      /Install-Module -Name SignPath -RequiredVersion \d+\.\d+\.\d+/u.test(run)
    ),
    'the SignPath module must be installed at an exact pinned version'
  );
  assert.ok(
    !values.includes('-MinimumVersion') && !values.includes('-MaximumVersion'),
    'a version range would let the collect contract drift with a PSGallery release'
  );
});

test('native host Windows resource metadata pins the product name and one version per build', () => {
  const buildScript = readText('rust/crates/openpath-native-host/build.rs');
  const cargoManifest = readText('rust/crates/openpath-native-host/Cargo.toml');

  assert.match(cargoManifest, /winresource\s*=\s*"[^"]+"/u);
  assert.match(buildScript, /WindowsResource::new\(\)/u);
  assert.match(buildScript, /resource\.set\("ProductName",\s*"OpenPath"\)/u);
  assert.match(buildScript, /resource\.set\("FileDescription",\s*"OpenPath Native Host"\)/u);
  assert.match(buildScript, /resource\.set\("OriginalFilename",\s*"OpenPath-NativeHost\.exe"\)/u);
  assert.match(buildScript, /resource\.set\("FileVersion",\s*&four_part\)/u);
  assert.match(
    buildScript,
    /resource\.set\("ProductVersion",\s*&four_part\)/u,
    'file and product versions must share the same four-part value'
  );
  assert.match(buildScript, /VERSION/u, 'the version must be derived from the VERSION file');
});
