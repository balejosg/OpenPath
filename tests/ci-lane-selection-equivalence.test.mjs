import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, extname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, test } from 'node:test';

import { CI_LANE_CATALOG, CI_PATH_GROUPS } from '../scripts/lib/ci-lane-catalog.mjs';
import { selectCiLanes } from '../scripts/select-ci-lanes.mjs';

const projectRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const fixtureRoot = resolve(projectRoot, 'tests/fixtures/ci-lane-selection');
const bodyMarker = '# --- oracle body ---\n';

export const ORACLE_FIXTURES = [
  {
    workflow: 'e2e-tests',
    workflowPath: '.github/workflows/e2e-tests.yml',
    mappings: [
      ['$EVENT_NAME', '${{ github.event_name }}'],
      ['$MANUAL_PLATFORM', "${{ github.event.inputs.platform || 'windows' }}"],
      ['$MANUAL_SUITE', "${{ github.event.inputs.suite || 'student-policy' }}"],
      ['$MANUAL_SSE_GROUP', "${{ github.event.inputs.student_policy_sse_group || 'auto' }}"],
      ['$PR_BASE_SHA', '${{ github.event.pull_request.base.sha }}'],
      ['$PR_HEAD_SHA', '${{ github.event.pull_request.head.sha }}'],
      ['$HEAD_SHA', '${{ github.sha }}'],
    ],
  },
  {
    workflow: 'ci',
    workflowPath: '.github/workflows/ci.yml',
    mappings: [
      ['$EVENT_NAME', '${{ github.event_name }}'],
      ['$PR_BASE_SHA', '${{ github.event.pull_request.base.sha }}'],
      ['$PR_HEAD_SHA', '${{ github.event.pull_request.head.sha }}'],
      ['$HEAD_SHA', '${{ github.sha }}'],
      ['$BEFORE_SHA', '${{ github.event.before }}'],
    ],
  },
  {
    workflow: 'installer-contracts',
    workflowPath: '.github/workflows/installer-contracts.yml',
    mappings: [
      ['$EVENT_NAME', '${{ github.event_name }}'],
      ['$PR_BASE_SHA', '${{ github.event.pull_request.base.sha }}'],
      ['$PR_HEAD_SHA', '${{ github.event.pull_request.head.sha }}'],
      ['$HEAD_SHA', '${{ github.sha }}'],
      ['$BEFORE_SHA', '${{ github.event.before }}'],
    ],
  },
];

function fixturePath(workflow) {
  return join(fixtureRoot, `${workflow}.detect.sh`);
}

export function extractRunBlock(workflowText) {
  const lines = workflowText.split('\n');
  const stepIndex = lines.indexOf('      - name: Detect changed paths');
  assert.notEqual(stepIndex, -1, 'workflow should contain the Detect changed paths step');

  let index = stepIndex;
  while (index < lines.length && lines[index] !== '        run: |') {
    index += 1;
  }
  assert.ok(index < lines.length, 'Detect changed paths should have a run block');
  index += 1;

  const body = [];
  for (; index < lines.length; index += 1) {
    const line = lines[index];
    if (line === '') {
      body.push('');
      continue;
    }
    if (!line.startsWith('          ')) {
      break;
    }
    body.push(line.slice(10));
  }

  while (body.length > 0 && body[body.length - 1] === '') {
    body.pop();
  }

  return `${body.join('\n')}\n`;
}

function fakeGitScript() {
  return [
    '#!/usr/bin/env bash',
    'case "$1" in',
    '  diff) printf \'%s\' "${ORACLE_DIFF_FILES:-}" ;;',
    '  show) printf \'%s\' "${ORACLE_SHOW_FILES:-}" ;;',
    '  *) printf \'%s\' "${ORACLE_OTHER_FILES:-}" ;;',
    'esac',
    '',
  ].join('\n');
}

function readOutputs(outputPath) {
  const text = readFileSync(outputPath, 'utf8');
  const outputs = {};

  for (const line of text.split(/\r?\n/)) {
    if (!line) {
      continue;
    }
    const separator = line.indexOf('=');
    assert.notEqual(separator, -1, `output line should contain '=': ${line}`);
    outputs[line.slice(0, separator)] = line.slice(separator + 1);
  }

  return outputs;
}

export function runOracle({
  workflow,
  event,
  changedFiles = [],
  diffFiles,
  showFiles,
  baseSha = '',
  prBaseSha = '',
  prHeadSha = '',
  headSha = 'HEAD_SHA',
  manualPlatform = '',
  manualSuite = '',
  manualSseGroup = '',
  pushDiffBaseReason = '',
}) {
  const fixture = ORACLE_FIXTURES.find((entry) => entry.workflow === workflow);
  assert.ok(fixture, `unknown oracle fixture: ${workflow}`);

  const tempDir = mkdtempSync(join(tmpdir(), 'openpath-ci-lane-oracle-'));
  const gitPath = join(tempDir, 'git');
  const outputPath = join(tempDir, 'github-output');
  const summaryPath = join(tempDir, 'github-summary');

  try {
    writeFileSync(gitPath, fakeGitScript());
    chmodSync(gitPath, 0o755);
    writeFileSync(outputPath, '');
    writeFileSync(summaryPath, '');

    const list = (files) => (files && files.length > 0 ? `${files.join('\n')}\n` : '');
    const result = spawnSync('bash', [fixturePath(workflow)], {
      cwd: projectRoot,
      encoding: 'utf8',
      env: {
        ...process.env,
        PATH: `${tempDir}:${process.env.PATH}`,
        EVENT_NAME: event,
        GITHUB_OUTPUT: outputPath,
        GITHUB_STEP_SUMMARY: summaryPath,
        PUSH_DIFF_BASE_SHA: baseSha,
        PUSH_DIFF_BASE_REASON: pushDiffBaseReason,
        PR_BASE_SHA: prBaseSha,
        PR_HEAD_SHA: prHeadSha,
        HEAD_SHA: headSha,
        BEFORE_SHA: baseSha,
        MANUAL_PLATFORM: manualPlatform,
        MANUAL_SUITE: manualSuite,
        MANUAL_SSE_GROUP: manualSseGroup,
        ORACLE_DIFF_FILES: list(diffFiles ?? changedFiles),
        ORACLE_SHOW_FILES: list(showFiles ?? changedFiles),
      },
    });

    assert.equal(
      result.status,
      0,
      `oracle ${workflow} failed\nstdout:\n${result.stdout}\nstderr:\n${result.stderr}`
    );

    return {
      outputs: readOutputs(outputPath),
      summary: readFileSync(summaryPath, 'utf8'),
      stdout: result.stdout,
      stderr: result.stderr,
    };
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
}

describe('ci lane selection oracle', () => {
  // The e2e-tests workflow shell was replaced by the selector in Task 3, so its
  // fixture has no workflow text left to guard. ci and installer-contracts still do.
  for (const fixture of ORACLE_FIXTURES.filter((entry) => entry.workflow !== 'e2e-tests')) {
    test(`${fixture.workflow} fixture body still equals the workflow run block`, () => {
      const fixtureText = readFileSync(fixturePath(fixture.workflow), 'utf8');
      const markerIndex = fixtureText.indexOf(bodyMarker);
      assert.notEqual(markerIndex, -1, 'fixture should contain the oracle body marker');

      let body = fixtureText.slice(markerIndex + bodyMarker.length);
      for (const [variable, expression] of fixture.mappings) {
        body = body.split(variable).join(expression);
      }

      const workflowText = readFileSync(resolve(projectRoot, fixture.workflowPath), 'utf8');
      assert.equal(
        body,
        extractRunBlock(workflowText),
        `${fixture.workflow} fixture drifted from ${fixture.workflowPath}`
      );
    });
  }

  test('e2e-tests oracle routes a Windows module to windows_e2e', () => {
    const { outputs } = runOracle({
      workflow: 'e2e-tests',
      event: 'push',
      changedFiles: ['windows/lib/DNS.psm1'],
      baseSha: 'base',
    });

    assert.equal(outputs.windows_e2e, 'true');
    assert.equal(outputs.linux_e2e, 'false');
  });

  test('ci oracle routes a Windows module to windows_bound', () => {
    const { outputs } = runOracle({
      workflow: 'ci',
      event: 'push',
      changedFiles: ['windows/lib/DNS.psm1'],
      baseSha: 'base',
    });

    assert.equal(outputs.windows_bound, 'true');
    assert.equal(outputs.linux_bound, 'false');
  });

  test('installer-contracts oracle ignores a Windows module', () => {
    const { outputs } = runOracle({
      workflow: 'installer-contracts',
      event: 'push',
      changedFiles: ['windows/lib/DNS.psm1'],
      baseSha: 'base',
    });

    assert.equal(outputs.installer_contracts, 'false');
  });
});

function representativeTrackedFiles() {
  const tracked = execFileSync('git', ['ls-files'], {
    cwd: projectRoot,
    encoding: 'utf8',
  })
    .trim()
    .split('\n');
  const seen = new Set();
  const files = [];

  for (const file of tracked.sort()) {
    const segments = file.split('/');
    const key = `${segments.slice(0, 2).join('/')}|${extname(file)}`;
    if (!seen.has(key)) {
      seen.add(key);
      files.push(file);
    }
  }

  return files;
}

function catalogLiteralFiles() {
  const files = new Set();

  function addRules(rules) {
    for (const rule of rules) {
      if (rule.group) {
        addRules(CI_PATH_GROUPS[rule.group]);
      } else if (rule.exact) {
        files.add(rule.exact);
      } else if (rule.prefix && !rule.prefix.endsWith('/')) {
        files.add(rule.prefix);
      }
    }
  }

  for (const catalog of Object.values(CI_LANE_CATALOG)) {
    for (const lane of catalog.lanes) {
      addRules(lane.rules);
      for (const example of [...lane.examples.positive, ...lane.examples.negative]) {
        files.add(example);
      }
    }
    if (catalog.releaseInfraOnly) {
      addRules(CI_PATH_GROUPS[catalog.releaseInfraOnly.group]);
    }
  }

  return [...files];
}

function corpusCasesFor(workflow) {
  const cases = [];

  for (const file of corpusFiles) {
    cases.push({ name: `single file ${file}`, changedFiles: [file], baseSha: 'base' });
  }

  const releaseFiles = [
    '.github/workflows/release-scripts.yml',
    'tests/repo-config/workflow-contracts.test.mjs',
  ];
  cases.push({ name: 'release infrastructure only', changedFiles: releaseFiles, baseSha: 'base' });
  cases.push({
    name: 'release infrastructure plus one product file',
    changedFiles: [...releaseFiles, 'windows/OpenPath.ps1'],
    baseSha: 'base',
  });
  cases.push({
    name: 'empty diff falls back to the head commit files',
    changedFiles: ['linux/lib/dns.sh'],
    diffFiles: [],
    showFiles: ['linux/lib/dns.sh'],
    baseSha: 'base',
  });
  cases.push({
    name: 'pull request base',
    event: 'pull_request',
    changedFiles: ['windows/lib/DNS.psm1'],
    prBaseSha: 'base',
    prHeadSha: 'head',
  });

  if (workflow === 'e2e-tests') {
    cases.push({
      name: 'no usable push diff base',
      changedFiles: null,
      baseReason: 'no usable base for oracle test',
    });

    for (const platform of ['all', 'linux', 'windows']) {
      for (const suite of ['all', 'e2e', 'student-policy', 'captive-portal']) {
        cases.push({
          name: `workflow_dispatch ${platform}/${suite}`,
          event: 'workflow_dispatch',
          manual: { platform, suite, sseGroup: 'auto' },
        });
      }
    }

    for (const sseGroup of ['auto', 'full', 'request-lifecycle', 'path-blocking', 'exemptions']) {
      cases.push({
        name: `workflow_dispatch SSE ${sseGroup}`,
        event: 'workflow_dispatch',
        manual: { platform: 'windows', suite: 'student-policy', sseGroup },
      });
    }
  } else {
    cases.push({ name: 'workflow_dispatch', event: 'workflow_dispatch', manual: {} });
  }

  return cases;
}

const corpusFiles = [
  ...new Set([...representativeTrackedFiles(), ...catalogLiteralFiles()]),
].sort();

describe('ci lane selector matches the frozen oracle', () => {
  for (const workflow of Object.keys(CI_LANE_CATALOG)) {
    test(`${workflow} agrees on the oracle corpus`, () => {
      const cases = corpusCasesFor(workflow);

      for (const testCase of cases) {
        const oracle = runOracle({
          workflow,
          event: testCase.event ?? 'push',
          changedFiles: testCase.changedFiles ?? [],
          diffFiles: testCase.diffFiles,
          showFiles: testCase.showFiles,
          baseSha: testCase.baseSha ?? '',
          prBaseSha: testCase.prBaseSha,
          prHeadSha: testCase.prHeadSha,
          manualPlatform: testCase.manual?.platform,
          manualSuite: testCase.manual?.suite,
          manualSseGroup: testCase.manual?.sseGroup,
          pushDiffBaseReason: testCase.baseReason,
        });

        const selected = selectCiLanes({
          workflow,
          event: testCase.event ?? 'push',
          changedFiles: testCase.changedFiles === undefined ? [] : testCase.changedFiles,
          baseReason: testCase.baseReason ?? '',
          baseSha: testCase.baseSha ?? '',
          manual: testCase.manual ?? {},
        });

        assert.deepEqual(
          selected.outputs,
          oracle.outputs,
          `${workflow}: ${testCase.name} should agree with the oracle`
        );
      }
    });
  }
});
