// Contract for the manual Windows canary publication workflow.
// Guarded files: .github/workflows/publish-windows-canary.yml,
// scripts/build-windows-agent-release.mjs.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { generateKeyPairSync, sign } from 'node:crypto';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { describe, test } from 'node:test';

import {
  AGENT_RELEASE_BUNDLE_PATH,
  assertBrowserReleaseEntries,
  buildBundleCanonicalText,
  buildCanonicalText,
  computeBuild,
  readSignatureBase64,
  verifyPublicationBundleSignature,
  verifyPublicationSignature,
} from '../scripts/build-windows-agent-release.mjs';
import {
  collectYamlScalars,
  assertNoYamlValueMatches,
  getAllSteps,
  getJob,
  getJobNeeds,
  getStepRuns,
  getTriggers,
  hasTrigger,
  readWorkflow,
  requireStep,
} from './repo-config/helpers/workflow-yaml.mjs';
import { projectRoot, readText } from './repo-config/support.mjs';

function hasOpenssl() {
  try {
    execFileSync('openssl', ['version'], { stdio: 'ignore' });
    return true;
  } catch {
    return false;
  }
}

/** The structured `run` script of one named step inside a parsed workflow job. */
function extractStepRunScript(job, stepName) {
  const step = requireStep(job, stepName);
  assert.equal(typeof step.run, 'string', `run block not found for step: ${stepName}`);
  return step.run;
}

function publicKeyXml(publicKey) {
  const jwk = publicKey.export({ format: 'jwk' });
  const modulus = Buffer.from(jwk.n, 'base64url').toString('base64');
  const exponent = Buffer.from(jwk.e, 'base64url').toString('base64');
  return `<RSAKeyValue><Modulus>${modulus}</Modulus><Exponent>${exponent}</Exponent></RSAKeyValue>`;
}

function samplePublication() {
  const files = [
    { path: 'lib/Alpha.psm1', sha256: '0'.repeat(64), contentBase64: 'YQ==' },
    { path: 'scripts/Run.ps1', sha256: '1'.repeat(64), contentBase64: 'Yg==' },
  ];
  const build = computeBuild(files);
  return {
    build,
    sourceSha: 'a'.repeat(40),
    signature: '',
    bundleSignature: '',
    bundle: {
      path: AGENT_RELEASE_BUNDLE_PATH,
      url: `${AGENT_RELEASE_BUNDLE_PATH}?build=${build}`,
      sha256: 'c'.repeat(64),
      size: 1234,
      fileCount: files.length,
    },
    files,
  };
}

const WORKFLOW_PATH = '.github/workflows/publish-windows-canary.yml';
const SCRIPT_PATH = 'scripts/build-windows-agent-release.mjs';

describe('publish Windows canary workflow contract', () => {
  test('is manual dispatch only and requires an exact SHA', () => {
    const workflow = readWorkflow(WORKFLOW_PATH);
    const triggers = getTriggers(workflow);
    const shaInput = triggers.workflow_dispatch?.inputs?.sha ?? {};

    assert.equal(hasTrigger(workflow, 'workflow_dispatch'), true);
    assert.equal(hasTrigger(workflow, 'push'), false);
    assert.equal(shaInput.required, true);
    assert.equal(shaInput.type, 'string');
    const checkoutSteps = getAllSteps(workflow).filter((step) =>
      step?.uses?.startsWith('actions/checkout@')
    );
    assert.ok(
      checkoutSteps.length > 0 &&
        checkoutSteps.every((step) => step.with?.ref === '${{ inputs.sha }}'),
      'every checkout step must use the exact dispatched SHA'
    );
  });

  test('publication depends on a successful Windows Pester run for that SHA', () => {
    const workflow = readWorkflow(WORKFLOW_PATH);
    const gate = getJob(workflow, 'require-windows-pester', WORKFLOW_PATH);
    const build = getJob(workflow, 'build', WORKFLOW_PATH);
    const publish = getJob(workflow, 'sign-and-publish', WORKFLOW_PATH);
    const gateScript = extractStepRunScript(
      gate,
      'Require a successful Windows Pester run for the exact SHA'
    );

    assert.ok(gateScript.includes('head_sha=${TARGET_SHA}'));
    assert.ok(gateScript.includes('conclusion == "success"'));
    assert.ok(gateScript.includes('Windows Agent Tests'));
    assert.deepEqual(getJobNeeds(build), ['require-windows-pester']);
    assert.deepEqual(getJobNeeds(publish), ['build']);
  });

  test('the Pester gate needs green CI and green runner shards for the exact SHA', () => {
    const workflow = readWorkflow(WORKFLOW_PATH);
    const gate = getJob(workflow, 'require-windows-pester', WORKFLOW_PATH);
    const script = extractStepRunScript(
      gate,
      'Require a successful Windows Pester run for the exact SHA'
    );
    const sha = 'a'.repeat(40);
    const runner = { name: 'Windows Agent Tests (Pester, shard 1/6)', conclusion: 'success' };
    const hosted = {
      name: 'Windows Agent Tests (Pester, hosted, shard 1/6)',
      conclusion: 'success',
    };
    const run = (conclusion, jobs) => ({ conclusion, jobs });

    const cases = [
      {
        label: 'both green',
        ci: run('success', [hosted]),
        lane: run('success', [runner]),
        ok: true,
      },
      {
        label: 'legacy SHA with runner shards in CI',
        ci: run('success', [hosted, runner]),
        ok: true,
      },
      { label: 'hosted only', ci: run('success', [hosted]), ok: false },
      {
        label: 'runner lane failed',
        ci: run('success', [hosted]),
        lane: run('failure', [runner]),
        ok: false,
      },
      {
        label: 'runner lane superseded',
        ci: run('success', [hosted]),
        lane: run('cancelled', [runner]),
        ok: false,
      },
      {
        label: 'runner shards skipped',
        ci: run('success', [hosted]),
        lane: run('success', [{ ...runner, conclusion: 'skipped' }]),
        ok: false,
      },
      { label: 'CI red', ci: run('failure', [hosted]), lane: run('success', [runner]), ok: false },
      { label: 'CI missing', lane: run('success', [runner]), ok: false },
    ];

    for (const { label, ci, lane, ok } of cases) {
      const scratch = mkdtempSync(path.join(tmpdir(), 'canary-pester-gate-'));
      try {
        const runs = { 'ci.yml': [1, ci], 'windows-runner-pester.yml': [2, lane] };
        for (const [file, [id, value]] of Object.entries(runs)) {
          writeFileSync(
            path.join(scratch, `runs-${file}.json`),
            JSON.stringify({ workflow_runs: value ? [{ id, conclusion: value.conclusion }] : [] })
          );
          writeFileSync(
            path.join(scratch, `jobs-${String(id)}.json`),
            JSON.stringify([{ jobs: value?.jobs ?? [] }])
          );
        }
        // A stand-in gh serves the recorded API answers for this SHA only.
        writeFileSync(
          path.join(scratch, 'gh'),
          [
            '#!/usr/bin/env bash',
            'case "$2" in',
            `  */workflows/*/runs\\?head_sha=${sha}*) f="\${2#*/workflows/}"; cat "$FIXTURES/runs-\${f%%/runs*}.json";;`,
            '  */runs/*/jobs*) f="${2#*/actions/runs/}"; cat "$FIXTURES/jobs-${f%%/jobs*}.json";;',
            '  *) echo "unexpected: $*" >&2; exit 1;;',
            'esac',
            '',
          ].join('\n'),
          { mode: 0o755 }
        );
        const result = spawnSync('bash', ['-eo', 'pipefail', '-c', script], {
          encoding: 'utf8',
          env: {
            ...process.env,
            PATH: `${scratch}:${process.env.PATH ?? ''}`,
            FIXTURES: scratch,
            GITHUB_REPOSITORY: 'example/openpath',
            TARGET_SHA: sha,
          },
        });
        assert.equal(result.status === 0, ok, `${label}: ${result.stdout}${result.stderr}`);
        if (!ok) {
          assert.match(result.stdout, /::error::/, `${label} should explain the refusal`);
        }
      } finally {
        rmSync(scratch, { recursive: true, force: true });
      }
    }
  });

  test('the signing key is available only in the protected environment job', () => {
    const workflow = readWorkflow(WORKFLOW_PATH);
    const build = getJob(workflow, 'build', WORKFLOW_PATH);
    const publish = getJob(workflow, 'sign-and-publish', WORKFLOW_PATH);
    const publishScalars = collectYamlScalars(publish).map((scalar) => scalar.value);
    const buildScalars = collectYamlScalars(build).map((scalar) => scalar.value);
    const signStep = requireStep(publish, 'Sign the canonical release texts');
    const publishStep = requireStep(publish, 'Publish the signed canary release');

    assert.equal(publish.environment, 'windows-canary-release');
    assert.equal(
      signStep.env?.OPENPATH_AGENT_RELEASE_SIGNING_KEY,
      '${{ secrets.OPENPATH_AGENT_RELEASE_SIGNING_KEY }}'
    );
    assert.ok(signStep.run.includes('openssl dgst -sha256 -sign'));
    assert.equal(publishStep.run.includes('--publish-only'), true);
    assert.equal(
      publishStep.env?.OPENPATH_AGENT_RELEASE_TOKEN,
      '${{ secrets.OPENPATH_AGENT_RELEASE_TOKEN }}'
    );
    assert.ok(!buildScalars.some((value) => value.includes('OPENPATH_AGENT_RELEASE_SIGNING_KEY')));
    assert.ok(!buildScalars.some((value) => value.includes('OPENPATH_AGENT_RELEASE_TOKEN')));
    assert.equal(
      publishScalars.filter((value) => value.includes('secrets.OPENPATH_AGENT_RELEASE_SIGNING_KEY'))
        .length,
      1
    );
  });

  test('builds the same file set the API serves and prints the build', () => {
    const workflow = readWorkflow(WORKFLOW_PATH);
    const build = getJob(workflow, 'build', WORKFLOW_PATH);
    const buildRuns = getStepRuns(build);
    const script = readText(SCRIPT_PATH);

    assert.ok(existsSync(`${projectRoot}/${SCRIPT_PATH}`));
    assert.ok(buildRuns.some((run) => run.includes('build-windows-agent-release.mjs')));
    assert.ok(buildRuns.some((run) => run.includes('--out "$RUNNER_TEMP/canary-release"')));
    assert.match(script, /buildWindowsAgentFileManifest/);
    assert.match(script, /openpath-agent-release-v1/);
    assert.match(script, /openpath-agent-release-v2/);
    assert.match(script, /buildStoredZip/);
    assert.match(script, /canonical-bundle\.txt/);
    assert.match(script, /agent-files\.zip/);
    assert.match(script, /files\.sort\(\(left, right\)/);
    assert.match(script, /computeBuild/);
    assert.match(script, /contentBase64/);
    assert.match(script, /console\.log\(`build=\$\{build\}`\)/);
  });

  test('the workflow signs both the v1 and bundle canonical texts', () => {
    const workflow = readWorkflow(WORKFLOW_PATH);
    const publish = getJob(workflow, 'sign-and-publish', WORKFLOW_PATH);
    const signStep = requireStep(publish, 'Sign the canonical release texts');
    const publishStep = requireStep(publish, 'Publish the signed canary release');

    assert.ok(signStep.run.includes('canonical-bundle.txt'));
    assert.ok(signStep.run.includes('canary-bundle-signature.bin'));
    assert.ok(
      publishStep.run.includes('--bundle-signature-file "$RUNNER_TEMP/canary-bundle-signature.bin"')
    );
  });

  // The workflow comes from the dispatch ref but the build script comes from
  // the target SHA. A SHA that predates the bundle writes no
  // canonical-bundle.txt and its script rejects --bundle-signature-file, so
  // re-publishing it (a canary rollback) must still sign and publish v1.
  test(
    'signs and passes the bundle signature only when the target SHA built a bundle',
    { skip: !hasOpenssl() },
    () => {
      const workflow = readWorkflow(WORKFLOW_PATH);
      const publish = getJob(workflow, 'sign-and-publish', WORKFLOW_PATH);
      const signScript = extractStepRunScript(publish, 'Sign the canonical release texts');
      const publishScript = extractStepRunScript(
        publish,
        'Publish the signed canary release'
      ).replaceAll('${{ inputs.replace_active }}', 'false');
      const { privateKey } = generateKeyPairSync('rsa', { modulusLength: 2048 });
      const signingKey = privateKey.export({ type: 'pkcs1', format: 'pem' });

      for (const withBundle of [false, true]) {
        const scratch = mkdtempSync(path.join(tmpdir(), 'canary-legacy-sha-'));
        try {
          const releaseDir = path.join(scratch, 'canary-release');
          mkdirSync(releaseDir);
          writeFileSync(path.join(releaseDir, 'canonical.txt'), 'openpath-agent-release-v1\n');
          if (withBundle) {
            writeFileSync(
              path.join(releaseDir, 'canonical-bundle.txt'),
              'openpath-agent-release-v2\n'
            );
          }
          mkdirSync(path.join(scratch, 'scripts'));
          writeFileSync(
            path.join(scratch, SCRIPT_PATH),
            "else if (arg === '--if-none-active') args.ifNoneActive = true;\n"
          );
          // A stand-in node records the publish arguments instead of
          // running the target SHA's script.
          const binDir = path.join(scratch, 'bin');
          mkdirSync(binDir);
          writeFileSync(
            path.join(binDir, 'node'),
            '#!/bin/sh\nprintf \'%s\\n\' "$@" > "$RUNNER_TEMP/node-args.txt"\n',
            { mode: 0o755 }
          );
          const env = {
            ...process.env,
            PATH: `${binDir}${path.delimiter}${process.env.PATH ?? ''}`,
            RUNNER_TEMP: scratch,
            OPENPATH_AGENT_RELEASE_SIGNING_KEY: signingKey,
            OPENPATH_API_URL: 'https://api.invalid',
            OPENPATH_AGENT_RELEASE_TOKEN: 'token',
            TARGET_SHA: 'a'.repeat(40),
          };

          execFileSync('bash', ['-c', signScript], { cwd: scratch, env, stdio: 'pipe' });
          execFileSync('bash', ['-c', publishScript], { cwd: scratch, env, stdio: 'pipe' });

          const args = readFileSync(path.join(scratch, 'node-args.txt'), 'utf8').split('\n');
          assert.ok(existsSync(path.join(scratch, 'canary-signature.bin')));
          assert.ok(args.includes('--signature-file'));
          assert.ok(args.includes('--publish-only'));
          assert.equal(
            existsSync(path.join(scratch, 'canary-bundle-signature.bin')),
            withBundle,
            `bundle signature file when withBundle=${String(withBundle)}`
          );
          assert.equal(
            args.includes('--bundle-signature-file'),
            withBundle,
            `--bundle-signature-file when withBundle=${String(withBundle)}`
          );
          assert.equal(existsSync(path.join(scratch, 'canary-signing-key.pem')), false);
        } finally {
          rmSync(scratch, { recursive: true, force: true });
        }
      }
    }
  );

  // The publish script also comes from the target SHA. One that predates the
  // canary slot latch rejects --if-none-active ("unknown argument"), which made
  // the 2026-12-10 canary publication of 7f4027b5 fail.
  test('passes --if-none-active only to a target script that knows it', () => {
    const workflow = readWorkflow(WORKFLOW_PATH);
    const publish = getJob(workflow, 'sign-and-publish', WORKFLOW_PATH);
    const template = extractStepRunScript(publish, 'Publish the signed canary release');

    const cases = [
      { replaceActive: 'false', knowsLatch: true, ok: true, latch: true },
      { replaceActive: 'false', knowsLatch: false, ok: false, latch: false },
      { replaceActive: 'true', knowsLatch: false, ok: true, latch: false },
      { replaceActive: 'true', knowsLatch: true, ok: true, latch: false },
    ];
    for (const { replaceActive, knowsLatch, ok, latch } of cases) {
      const label = `replace_active=${replaceActive} knowsLatch=${String(knowsLatch)}`;
      const scratch = mkdtempSync(path.join(tmpdir(), 'canary-latch-'));
      try {
        mkdirSync(path.join(scratch, 'scripts'));
        writeFileSync(
          path.join(scratch, SCRIPT_PATH),
          knowsLatch
            ? "else if (arg === '--if-none-active') args.ifNoneActive = true;\n"
            : "else if (arg === '--publish-only') args.publishOnly = true;\n"
        );
        const binDir = path.join(scratch, 'bin');
        mkdirSync(binDir);
        writeFileSync(
          path.join(binDir, 'node'),
          '#!/bin/sh\nprintf \'%s\\n\' "$@" > "$RUNNER_TEMP/node-args.txt"\n',
          { mode: 0o755 }
        );
        const env = {
          ...process.env,
          PATH: `${binDir}${path.delimiter}${process.env.PATH ?? ''}`,
          RUNNER_TEMP: scratch,
          TARGET_SHA: 'a'.repeat(40),
        };
        const script = template.replaceAll('${{ inputs.replace_active }}', replaceActive);
        let output = '';
        let succeeded = true;
        try {
          execFileSync('bash', ['-c', script], { cwd: scratch, env, stdio: 'pipe' });
        } catch (error) {
          succeeded = false;
          output = `${String(error.stdout)}${String(error.stderr)}`;
        }

        assert.equal(succeeded, ok, label);
        const argsFile = path.join(scratch, 'node-args.txt');
        if (!ok) {
          assert.equal(existsSync(argsFile), false, `${label}: must not publish`);
          assert.match(output, /replace_active=true/, label);
          continue;
        }
        const args = readFileSync(argsFile, 'utf8').split('\n');
        assert.equal(args.includes('--if-none-active'), latch, label);
      } finally {
        rmSync(scratch, { recursive: true, force: true });
      }
    }
  });

  test('the published signature is the raw openssl output, never base64 text', () => {
    const workflow = readWorkflow(WORKFLOW_PATH);
    const publish = getJob(workflow, 'sign-and-publish', WORKFLOW_PATH);
    const commands = getStepRuns(publish).join('\n');

    assert.ok(commands.includes('-out "$RUNNER_TEMP/canary-signature.bin"'));
    assert.ok(commands.includes('--signature-file "$RUNNER_TEMP/canary-signature.bin"'));
    assert.doesNotMatch(commands, /\bbase64\b/);
    assert.doesNotMatch(commands, /\.b64\b/);
  });

  test('what CI signs is what an agent verifies, end to end with a throwaway key', () => {
    const scratch = mkdtempSync(path.join(tmpdir(), 'canary-sign-'));
    try {
      const { privateKey, publicKey } = generateKeyPairSync('rsa', { modulusLength: 3072 });
      const publication = samplePublication();
      const canonicalPath = path.join(scratch, 'canonical.txt');
      writeFileSync(
        canonicalPath,
        buildCanonicalText(publication.files, publication.build, publication.sourceSha),
        'utf8'
      );
      const signaturePath = path.join(scratch, 'canary-signature.bin');
      if (hasOpenssl()) {
        const keyPath = path.join(scratch, 'key.pem');
        writeFileSync(keyPath, privateKey.export({ type: 'pkcs8', format: 'pem' }));
        // The workflow's sign step, verbatim.
        execFileSync('openssl', [
          'dgst',
          '-sha256',
          '-sign',
          keyPath,
          '-out',
          signaturePath,
          canonicalPath,
        ]);
      } else {
        writeFileSync(signaturePath, sign('sha256', readFileSync(canonicalPath), privateKey));
      }
      const xml = publicKeyXml(publicKey);

      publication.signature = readSignatureBase64(signaturePath);
      assert.equal(Buffer.from(publication.signature, 'base64').length, 384);
      assert.equal(verifyPublicationSignature(publication, xml), true);

      const bundleCanonicalPath = path.join(scratch, 'canonical-bundle.txt');
      writeFileSync(
        bundleCanonicalPath,
        buildBundleCanonicalText(
          publication.files,
          publication.build,
          publication.sourceSha,
          publication.bundle
        ),
        'utf8'
      );
      const bundleSignaturePath = path.join(scratch, 'bundle-signature.bin');
      if (hasOpenssl()) {
        const keyPath = path.join(scratch, 'key.pem');
        writeFileSync(keyPath, privateKey.export({ type: 'pkcs8', format: 'pem' }));
        execFileSync('openssl', [
          'dgst',
          '-sha256',
          '-sign',
          keyPath,
          '-out',
          bundleSignaturePath,
          bundleCanonicalPath,
        ]);
      } else {
        writeFileSync(
          bundleSignaturePath,
          sign('sha256', readFileSync(bundleCanonicalPath), privateKey)
        );
      }
      publication.bundleSignature = readSignatureBase64(bundleSignaturePath);
      assert.equal(verifyPublicationBundleSignature(publication, xml), true);

      // Any changed bundle field invalidates only the v2 signature.
      const signedBundle = { ...publication.bundle };
      publication.bundle.sha256 = 'd'.repeat(64);
      assert.equal(verifyPublicationBundleSignature(publication, xml), false);
      assert.equal(verifyPublicationSignature(publication, xml), true);
      publication.bundle = signedBundle;

      // The defect this guards: a base64 text file passed as the signature file.
      const base64TextPath = path.join(scratch, 'canary-signature.b64');
      writeFileSync(base64TextPath, readFileSync(signaturePath).toString('base64'));
      publication.signature = readSignatureBase64(base64TextPath);
      assert.equal(verifyPublicationSignature(publication, xml), false);

      // A changed file hash after signing never verifies.
      publication.signature = readSignatureBase64(signaturePath);
      publication.files[0].sha256 = '2'.repeat(64);
      assert.equal(verifyPublicationSignature(publication, xml), false);
    } finally {
      rmSync(scratch, { recursive: true, force: true });
    }
  });

  test('the canary carries the signed Firefox release that stable ships', () => {
    const workflow = readWorkflow(WORKFLOW_PATH);
    const build = getJob(workflow, 'build', WORKFLOW_PATH);
    const firefoxStep = requireStep(build, 'Restore the signed Firefox release for this SHA');

    assert.equal(firefoxStep.uses, './.github/actions/prepare-firefox-release-artifacts');
    assert.equal(firefoxStep.with?.['sign-on-cache-miss'], 'false');
    assert.equal(firefoxStep.with?.['require-signed-artifacts'], 'true');
    assertNoYamlValueMatches(
      build,
      'secrets.WEB_EXT',
      'the build job must not reference the AMO signing secrets'
    );
    assertNoYamlValueMatches(
      build,
      /chromium/i,
      'the build job must not build a Chromium extension'
    );

    const complete = [
      { path: 'browser-extension/firefox-release/metadata.json' },
      { path: 'browser-extension/firefox-release/openpath-firefox-extension.xpi' },
      { path: 'lib/Alpha.psm1' },
    ];
    assert.deepEqual(assertBrowserReleaseEntries(complete), {
      required: [
        'browser-extension/firefox-release/metadata.json',
        'browser-extension/firefox-release/openpath-firefox-extension.xpi',
      ],
    });
    assert.throws(
      () => assertBrowserReleaseEntries(complete.filter((file) => !file.path.endsWith('.xpi'))),
      /openpath-firefox-extension\.xpi/
    );
  });
});
