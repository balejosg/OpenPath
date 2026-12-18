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
import { readText } from './support.mjs';

const WORKFLOW = '.github/workflows/native-host-signing.yml';
const ACTION_PIN =
  'signpath/github-action-submit-signing-request@f6d04783b4569d051e0c80105fe66e82819d0092';

test('signing workflow only runs on main, on hosted runners, with the code-signing environment', () => {
  const workflow = readText(WORKFLOW);

  assert.ok(workflow.includes('branches: [main]'), 'the push trigger must be limited to main');
  assert.ok(
    !workflow.includes('pull_request'),
    'the signing channel must never run for pull requests'
  );
  assert.ok(
    !workflow.includes('self-hosted'),
    'SignPath OSS requires every job to run on GitHub-hosted runners'
  );
  assert.ok(workflow.includes('runs-on: windows-latest'), 'hosted Windows runner required');
  assert.ok(
    workflow.includes('environment: code-signing'),
    'the secret must come from the code-signing environment (main only)'
  );
  assert.ok(
    workflow.includes(
      "github.repository == 'balejosg/OpenPath' && github.ref == 'refs/heads/main'"
    ),
    'the job must fail closed outside the canonical repository and main'
  );
});

test('signing workflow submits through the pinned SignPath action by artifact id', () => {
  const workflow = readText(WORKFLOW);

  assert.ok(
    workflow.includes(ACTION_PIN),
    'the SignPath submit action must be pinned by commit SHA'
  );
  assert.ok(
    !/signpath\/github-action-submit-signing-request@v\d/u.test(workflow),
    'a floating action tag must never be used for the signing channel'
  );
  assert.ok(
    workflow.includes('actions/upload-artifact@v7'),
    'the artifact must be uploaded with actions/upload-artifact before submission'
  );
  assert.ok(
    workflow.includes('github-artifact-id: ${{ steps.upload.outputs.artifact-id }}'),
    'the submission must reference the uploaded artifact id'
  );
});

test('signing workflow searches for an existing signed hash before signing again', () => {
  const workflow = readText(WORKFLOW);

  assert.ok(
    workflow.includes('releases/tags/native-host-signing'),
    'the rolling signing release is the durable storage for signed assets'
  );
  assert.ok(
    workflow.includes('OpenPath-NativeHost-$sourceSha.exe'),
    'the existence probe must check the asset named by the current source hash'
  );
  assert.ok(workflow.includes('signed_exists'), 'the probe result must gate the job steps');
  assert.ok(
    workflow.includes("steps.state.outputs.signed_exists == 'false'"),
    'compile, submit and collect must only run when no signed asset exists'
  );
  assert.ok(
    workflow.includes('signing_request_id'),
    'a failed collect must be recoverable by dispatching the existing request id'
  );
});

test('signing workflow probes the release without leaving a failing native exit code', () => {
  const workflow = readText(WORKFLOW);

  // The Actions pwsh wrapper appends `exit $LASTEXITCODE`; a deliberately
  // failing native probe (a missing release) would fail the whole step without
  // any error text. The probe must be a catchable PowerShell call and the
  // script must not end with a stale failing exit code.
  assert.ok(
    workflow.includes('Invoke-RestMethod'),
    'the existence probe must use a catchable PowerShell call, not a failing native command'
  );
  assert.ok(
    !workflow.includes('gh api "repos/${{ github.repository }}/releases/tags/native-host-signing"'),
    'the release probe must not fail through the native gh exit code'
  );
  assert.ok(
    workflow.includes('$LASTEXITCODE = 0'),
    'the workflow must reset a tolerated native exit code before the step ends'
  );
});

test('signing workflow skips the signature visibly when the secret is absent', () => {
  const workflow = readText(WORKFLOW);

  assert.ok(
    workflow.includes("SIGNPATH_CONFIGURED: ${{ secrets.SIGNPATH_API_TOKEN != ''"),
    'the workflow must detect the configured signing channel through the environment'
  );
  assert.ok(
    workflow.includes("if: env.SIGNPATH_CONFIGURED == 'false'"),
    'the skip notice must run when the channel is not configured'
  );
  assert.ok(
    workflow.includes('::warning title=Native host signing skipped::'),
    'the skip must be visible in the run annotations'
  );
  assert.ok(
    workflow.includes("if: env.SIGNPATH_CONFIGURED == 'true'"),
    'submit and collect must be gated on the configured signing channel'
  );
});

test('signing workflow passes the token through the environment, never through run scripts', () => {
  const workflow = readText(WORKFLOW);

  // A secret interpolated into `run:` text ends up in the generated script
  // (and potentially in a log line); the token must travel via the environment.
  for (const chunk of workflow.split('\n      - ').slice(1)) {
    const runIndex = chunk.indexOf('run: |');
    if (runIndex < 0) {
      continue;
    }
    const stepName = chunk.split('\n')[0].trim();
    assert.ok(
      !chunk.slice(runIndex).includes('${{ secrets.'),
      `no secret may be interpolated inside a run script (step: ${stepName})`
    );
  }

  assert.ok(
    workflow.includes('SIGNPATH_API_TOKEN: ${{ secrets.SIGNPATH_API_TOKEN }}'),
    'the secret must be exposed to the collect step through the environment'
  );
  assert.ok(
    workflow.includes('-ApiToken $env:SIGNPATH_API_TOKEN'),
    'the collect script must read the token from the environment'
  );
  assert.ok(
    workflow.includes('SIGNPATH_ORGANIZATION_ID: ${{ vars.SIGNPATH_ORGANIZATION_ID }}'),
    'the organization id must be exposed to the collect step through the environment'
  );
  assert.ok(
    workflow.includes('-OrganizationId $env:SIGNPATH_ORGANIZATION_ID'),
    'the collect script must read the organization id from the environment'
  );
});

test('signing workflow never interpolates inputs into run scripts and validates the request id (Phase 8c)', () => {
  const workflow = readText(WORKFLOW);

  // Every `run: |` body must stay free of workflow-level interpolation, so a
  // dispatched input can never reshape the generated script; the run blocks
  // are discovered structurally instead of trusting the one known step.
  const runBlocks = [];
  const lines = workflow.split('\n');
  for (let index = 0; index < lines.length; index++) {
    const match = /^(\s*)run: \|\s*$/u.exec(lines[index]);
    if (!match) {
      continue;
    }
    const blockIndent = match[1].length;
    const body = [];
    for (let cursor = index + 1; cursor < lines.length; cursor++) {
      const line = lines[cursor];
      if (line.trim() !== '' && line.search(/\S/) <= blockIndent) {
        break;
      }
      body.push(line);
    }
    runBlocks.push(body.join('\n'));
  }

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

  assert.ok(
    workflow.includes('REQUEST_ID_INPUT: ${{ inputs.signing_request_id }}'),
    'the collect-only input must travel through the environment'
  );
  assert.ok(
    workflow.includes('$requestId = [string]$env:REQUEST_ID_INPUT'),
    'the script must read the request id from the environment'
  );
  assert.match(
    workflow,
    /\[0-9a-fA-F\]\{8\}-\[0-9a-fA-F\]\{4\}-\[0-9a-fA-F\]\{4\}-\[0-9a-fA-F\]\{4\}-\[0-9a-fA-F\]\{12\}/u,
    'the request id format must be validated before use'
  );
});

test('signing workflow installs the SignPath PowerShell module at one pinned version', () => {
  const workflow = readText(WORKFLOW);

  assert.match(
    workflow,
    /Install-Module -Name SignPath -RequiredVersion \d+\.\d+\.\d+/u,
    'the SignPath module must be installed at an exact pinned version'
  );
  assert.ok(
    !workflow.includes('-MinimumVersion') && !workflow.includes('-MaximumVersion'),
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
