import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { describe, test } from 'node:test';

import { CI_LANE_CATALOG, CI_PATH_GROUPS } from '../scripts/lib/ci-lane-catalog.mjs';
import { selectCiLanes } from '../scripts/select-ci-lanes.mjs';
import { getJob, readWorkflow } from './repo-config/helpers/workflow-yaml.mjs';

const projectRoot = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const E2E_LANES = [
  'linux_e2e',
  'windows_e2e',
  'linux_student_policy',
  'windows_student_policy',
  'windows_captive_portal',
  'linux_contract_scenarios',
  'windows_contract_scenarios',
];

function selected(options) {
  return selectCiLanes({
    workflow: options.workflow,
    event: options.event ?? 'push',
    changedFiles: options.changedFiles === undefined ? [] : options.changedFiles,
    baseReason: options.baseReason ?? '',
    baseSha: options.baseSha ?? 'base-sha',
    manual: options.manual ?? {},
  });
}

function outputsOf(options) {
  return selected(options).outputs;
}

function ruleShapeErrors(rule) {
  const keys = ['prefix', 'exact', 'pattern', 'group'].filter((key) =>
    Object.prototype.hasOwnProperty.call(rule, key)
  );
  if (keys.length !== 1) {
    return [
      `rule should have exactly one of prefix, exact, pattern or group: ${JSON.stringify(rule)}`,
    ];
  }
  if (keys[0] === 'group') {
    return typeof rule.group === 'string' && CI_PATH_GROUPS[rule.group]
      ? []
      : [`unknown group: ${rule.group}`];
  }
  if (keys[0] === 'pattern') {
    return rule.pattern instanceof RegExp
      ? []
      : [`pattern is not a RegExp: ${JSON.stringify(rule)}`];
  }
  return typeof rule[keys[0]] === 'string' && rule[keys[0]].length > 0
    ? []
    : [`${keys[0]} should be a non-empty string: ${JSON.stringify(rule)}`];
}

function declaredOutputs(workflow) {
  const parsed = readWorkflow(workflow.file);
  const job = getJob(parsed, 'detect-relevant-changes', workflow.file);
  assert.ok(
    job.outputs && typeof job.outputs === 'object' && Object.keys(job.outputs).length > 0,
    `${workflow.file} should declare job outputs`
  );
  return Object.keys(job.outputs);
}

function workflowEntries() {
  return Object.entries(CI_LANE_CATALOG).map(([name, catalog]) => ({
    name,
    catalog,
    file: {
      'e2e-tests': '.github/workflows/e2e-tests.yml',
      ci: '.github/workflows/ci.yml',
      'installer-contracts': '.github/workflows/installer-contracts.yml',
    }[name],
  }));
}

describe('ci lane catalog', () => {
  for (const { name, catalog, file } of workflowEntries()) {
    test(`${name} lanes declare outputs that the workflow publishes`, () => {
      const declared = declaredOutputs({ file });
      const laneOutputs = catalog.lanes.map((lane) => lane.output);
      const allOutputs = [...laneOutputs];

      if (catalog.releaseInfraOnly) {
        allOutputs.push(catalog.releaseInfraOnly.output);
      }
      assert.equal(new Set(allOutputs).size, allOutputs.length, 'output names should be unique');
      for (const output of allOutputs) {
        assert.ok(declared.includes(output), `${name} should declare output ${output}`);
      }
    });

    test(`${name} lanes have valid rules and at least two examples each way`, () => {
      for (const lane of catalog.lanes) {
        assert.ok(Array.isArray(lane.rules) && lane.rules.length > 0, `${lane.output} rules`);
        for (const error of lane.rules.flatMap(ruleShapeErrors)) {
          assert.fail(`${lane.output}: ${error}`);
        }
        if (lane.exclude !== undefined) {
          assert.ok(Array.isArray(lane.exclude), `${lane.output} exclude rules should be an array`);
          for (const error of lane.exclude.flatMap(ruleShapeErrors)) {
            assert.fail(`${lane.output} exclude: ${error}`);
          }
        }
        assert.ok(
          Array.isArray(lane.examples?.positive) && lane.examples.positive.length >= 2,
          `${lane.output} should have at least two positive examples`
        );
        assert.ok(
          Array.isArray(lane.examples?.negative) && lane.examples.negative.length >= 2,
          `${lane.output} should have at least two negative examples`
        );
      }
    });
  }

  test('every catalog example selects or skips its lane as declared', () => {
    for (const { name, catalog } of workflowEntries()) {
      for (const lane of catalog.lanes) {
        for (const file of lane.examples.positive) {
          const outputs = outputsOf({ workflow: name, changedFiles: [file] });
          assert.equal(outputs[lane.output], 'true', `${file} should select ${lane.output}`);
        }
        for (const file of lane.examples.negative) {
          const outputs = outputsOf({ workflow: name, changedFiles: [file] });
          assert.equal(outputs[lane.output], 'false', `${file} should not select ${lane.output}`);
        }
      }
    }
  });
});

describe('e2e-tests lane selector', () => {
  test('Linux endpoint files select only the Linux lanes', () => {
    const outputs = outputsOf({ workflow: 'e2e-tests', changedFiles: ['linux/lib/dns.sh'] });
    assert.equal(outputs.linux_e2e, 'true');
    assert.equal(outputs.linux_student_policy, 'true');
    assert.equal(outputs.linux_contract_scenarios, 'true');
    assert.equal(outputs.windows_e2e, 'false');
    assert.equal(outputs.windows_student_policy, 'false');
    assert.equal(outputs.windows_captive_portal, 'false');
    assert.equal(outputs.windows_contract_scenarios, 'false');
  });

  test('Windows firewall files select the Windows lanes with full SSE coverage', () => {
    const outputs = outputsOf({
      workflow: 'e2e-tests',
      changedFiles: ['windows/lib/Firewall.psm1'],
    });
    assert.equal(outputs.windows_e2e, 'true');
    assert.equal(outputs.windows_student_policy, 'true');
    assert.equal(outputs.windows_captive_portal, 'true');
    assert.equal(outputs.windows_contract_scenarios, 'true');
    assert.equal(outputs.windows_student_policy_sse_group, 'full');
  });

  test('request service files select both student-policy lanes with a narrow SSE group', () => {
    const outputs = outputsOf({
      workflow: 'e2e-tests',
      changedFiles: ['api/src/services/request-query.service.ts'],
    });
    assert.equal(outputs.linux_student_policy, 'true');
    assert.equal(outputs.windows_student_policy, 'true');
    assert.equal(outputs.windows_student_policy_sse_group, 'request-lifecycle');
  });

  test('release infrastructure only skips every lane', () => {
    const outputs = outputsOf({
      workflow: 'e2e-tests',
      changedFiles: ['.github/workflows/release-scripts.yml'],
    });
    assert.equal(outputs.release_infra_only, 'true');
    for (const lane of E2E_LANES) {
      assert.equal(outputs[lane], 'false', `${lane} should be skipped`);
    }
  });

  test('release infrastructure plus a product file does not skip the lanes', () => {
    const outputs = outputsOf({
      workflow: 'e2e-tests',
      changedFiles: ['.github/workflows/release-scripts.yml', 'windows/OpenPath.ps1'],
    });
    assert.equal(outputs.release_infra_only, 'false');
    assert.equal(outputs.windows_e2e, 'true');
    assert.equal(outputs.windows_student_policy, 'true');
    assert.equal(outputs.windows_captive_portal, 'true');
  });

  test('documentation only selects nothing', () => {
    const outputs = outputsOf({ workflow: 'e2e-tests', changedFiles: ['docs/INDEX.md'] });
    for (const lane of E2E_LANES) {
      assert.equal(outputs[lane], 'false', `${lane} should be false`);
    }
    assert.equal(outputs.release_infra_only, 'false');
  });

  test('Windows test-only changes keep CI coverage but select no E2E lane', () => {
    for (const file of [
      'windows/tests/Windows.ProxmoxWindowsLab.Tests.ps1',
      'windows/offline-installer/tests/trailer-roundtrip.test.mjs',
    ]) {
      const ciOutputs = outputsOf({ workflow: 'ci', changedFiles: [file] });
      assert.equal(ciOutputs.windows_bound, 'true', `${file} should select ci windows_bound`);

      const e2eOutputs = outputsOf({ workflow: 'e2e-tests', changedFiles: [file] });
      for (const lane of E2E_LANES) {
        assert.equal(e2eOutputs[lane], 'false', `${file} should not select ${lane}`);
      }
    }
  });

  test('mixed Windows test and product changes still select the Windows E2E lanes', () => {
    const outputs = outputsOf({
      workflow: 'e2e-tests',
      changedFiles: ['windows/tests/Windows.ProxmoxWindowsLab.Tests.ps1', 'windows/lib/DNS.psm1'],
    });
    assert.equal(outputs.windows_e2e, 'true');
    assert.equal(outputs.windows_student_policy, 'true');
    assert.equal(outputs.windows_captive_portal, 'true');
    assert.equal(outputs.windows_contract_scenarios, 'true');
  });

  test('API test-only changes keep delivery contracts but select no E2E lane', () => {
    const file = 'api/tests/health.test.ts';
    const ciOutputs = outputsOf({ workflow: 'ci', changedFiles: [file] });
    assert.equal(ciOutputs.delivery_contracts, 'true');
    assert.equal(ciOutputs.linux_bound, 'false');
    assert.equal(ciOutputs.windows_bound, 'false');

    const e2eOutputs = outputsOf({ workflow: 'e2e-tests', changedFiles: [file] });
    for (const lane of E2E_LANES) {
      assert.equal(e2eOutputs[lane], 'false', `${file} should not select ${lane}`);
    }
  });

  test('mixed API test and product changes still select both student-policy lanes', () => {
    const outputs = outputsOf({
      workflow: 'e2e-tests',
      changedFiles: ['api/tests/health.test.ts', 'api/src/services/request-query.service.ts'],
    });
    assert.equal(outputs.linux_student_policy, 'true');
    assert.equal(outputs.windows_student_policy, 'true');
  });

  test('installer-contract API tests still select windows_e2e intentionally', () => {
    const outputs = outputsOf({
      workflow: 'e2e-tests',
      changedFiles: ['api/tests/windows-offline-installer-contract.test.ts'],
    });
    assert.equal(outputs.windows_e2e, 'true');
    assert.equal(outputs.windows_student_policy, 'false');
  });

  test('a missing diff base selects every lane and explains why', () => {
    const result = selected({
      workflow: 'e2e-tests',
      changedFiles: null,
      baseReason: 'no successful run found',
    });
    for (const lane of E2E_LANES) {
      assert.equal(result.outputs[lane], 'true', `${lane} should be selected`);
    }
    assert.equal(result.outputs.release_infra_only, 'false');
    assert.equal(result.outputs.windows_student_policy_sse_group, 'full');
    assert.match(result.outputs.windows_student_policy_sse_reason, /no successful run found/);
    assert.ok(
      result.summaryLines.some((line) => line.includes('no successful run found')),
      'summary should name the missing base reason'
    );
  });

  test('workflow_dispatch follows the manual matrix', () => {
    const windowsStudent = outputsOf({
      workflow: 'e2e-tests',
      event: 'workflow_dispatch',
      manual: { platform: 'windows', suite: 'student-policy', sseGroup: 'auto' },
    });
    assert.equal(windowsStudent.windows_student_policy, 'true');
    for (const lane of E2E_LANES.filter((lane) => lane !== 'windows_student_policy')) {
      assert.equal(windowsStudent[lane], 'false', `${lane} should be false`);
    }

    const all = outputsOf({
      workflow: 'e2e-tests',
      event: 'workflow_dispatch',
      manual: { platform: 'all', suite: 'all', sseGroup: 'auto' },
    });
    for (const lane of E2E_LANES) {
      assert.equal(all[lane], 'true', `${lane} should be selected`);
    }

    const unsupported = outputsOf({
      workflow: 'e2e-tests',
      event: 'workflow_dispatch',
      manual: { platform: 'linux', suite: 'captive-portal', sseGroup: 'auto' },
    });
    for (const lane of E2E_LANES) {
      assert.equal(unsupported[lane], 'false', `${lane} should be false`);
    }
  });

  test('workflow_dispatch honours the SSE group override', () => {
    const outputs = outputsOf({
      workflow: 'e2e-tests',
      event: 'workflow_dispatch',
      manual: { platform: 'windows', suite: 'student-policy', sseGroup: 'exemptions' },
    });
    assert.equal(outputs.windows_student_policy_sse_group, 'exemptions');
  });

  test('prefix rules match special characters literally and respect path boundaries', () => {
    const outputs = outputsOf({
      workflow: 'e2e-tests',
      changedFiles: ['tests/contracts/scenarios/reporte + (1).bats'],
    });
    assert.equal(outputs.linux_contract_scenarios, 'true');
    assert.equal(outputs.windows_contract_scenarios, 'true');

    const sibling = outputsOf({ workflow: 'e2e-tests', changedFiles: ['linux-notes/readme.txt'] });
    assert.equal(sibling.linux_e2e, 'false');
  });

  test('student-policy runners and Windows security harnesses select their lanes', () => {
    for (const [file, lane] of [
      ['tests/e2e/ci/run-linux-student-flow.sh', 'linux_student_policy'],
      ['tests/e2e/ci/run-windows-student-flow.ps1', 'windows_student_policy'],
      ['tests/selenium/student-policy-flow.e2e.ts', 'linux_student_policy'],
      ['tests/selenium/student-policy-flow.e2e.ts', 'windows_student_policy'],
      ['tests/e2e/ci/run-windows-browser-boundary-ci.ps1', 'windows_student_policy'],
      ['tests/e2e/ci/DisposableWindowsTarget.psm1', 'windows_student_policy'],
      ['tests/e2e/ci/BrowserBoundaryProbe.psm1', 'windows_student_policy'],
      ['tests/e2e/ci/Test-InstalledBoundaryNative.ps1', 'windows_student_policy'],
      ['tests/e2e/ci/run-windows-offline-installer-exe.ps1', 'windows_student_policy'],
    ]) {
      const outputs = outputsOf({ workflow: 'e2e-tests', changedFiles: [file] });
      assert.equal(outputs[lane], 'true', `${file} should select ${lane}`);
    }
  });
});

describe('ci lane selector', () => {
  test('Linux BATS files select linux_bound only', () => {
    const outputs = outputsOf({ workflow: 'ci', changedFiles: ['tests/dns.bats'] });
    assert.equal(outputs.linux_bound, 'true');
    assert.equal(outputs.windows_bound, 'false');
  });

  test('Windows files select windows_bound and delivery contracts', () => {
    const outputs = outputsOf({ workflow: 'ci', changedFiles: ['windows/lib/DNS.psm1'] });
    assert.equal(outputs.windows_bound, 'true');
    assert.equal(outputs.delivery_contracts, 'true');
    assert.equal(outputs.rust_bound, 'false');
  });

  test('Rust workspace files select rust_bound and the Linux/Windows/delivery lanes', () => {
    const outputs = outputsOf({
      workflow: 'ci',
      changedFiles: ['rust/crates/openpath-core/src/lib.rs'],
    });
    assert.equal(outputs.rust_bound, 'true');
    assert.equal(outputs.linux_bound, 'true');
    assert.equal(outputs.windows_bound, 'true');
    assert.equal(outputs.delivery_contracts, 'true');
  });

  test('workflow files select every ci lane', () => {
    const outputs = outputsOf({
      workflow: 'ci',
      changedFiles: ['.github/workflows/e2e-tests.yml'],
    });
    assert.equal(outputs.linux_bound, 'true');
    assert.equal(outputs.windows_bound, 'true');
    assert.equal(outputs.delivery_contracts, 'true');
    assert.equal(outputs.rust_bound, 'true');
  });

  test('the runner Pester workflow selects windows_bound', () => {
    const outputs = outputsOf({
      workflow: 'ci',
      changedFiles: ['.github/workflows/windows-runner-pester.yml'],
    });
    assert.equal(outputs.windows_bound, 'true');
    assert.equal(outputs.linux_bound, 'false');
  });

  test('workflow_dispatch selects every ci lane', () => {
    const outputs = outputsOf({ workflow: 'ci', event: 'workflow_dispatch' });
    assert.equal(outputs.linux_bound, 'true');
    assert.equal(outputs.windows_bound, 'true');
    assert.equal(outputs.delivery_contracts, 'true');
    assert.equal(outputs.rust_bound, 'true');
    assert.equal(outputs.virtualbox_bound, 'true');
  });
});

describe('installer-contracts lane selector', () => {
  test('VERSION selects the installer contracts lane', () => {
    const outputs = outputsOf({ workflow: 'installer-contracts', changedFiles: ['VERSION'] });
    assert.equal(outputs.installer_contracts, 'true');
  });

  test('Windows endpoint files do not select the installer contracts lane', () => {
    const outputs = outputsOf({
      workflow: 'installer-contracts',
      changedFiles: ['windows/OpenPath.ps1'],
    });
    assert.equal(outputs.installer_contracts, 'false');
  });

  test('workflow_dispatch selects the installer contracts lane', () => {
    const outputs = outputsOf({ workflow: 'installer-contracts', event: 'workflow_dispatch' });
    assert.equal(outputs.installer_contracts, 'true');
  });
});

function fakeGitScript() {
  return [
    '#!/usr/bin/env bash',
    'if [ "${ORACLE_GIT_STATUS:-0}" != "0" ]; then',
    '  echo "fake git failure" >&2',
    '  exit "${ORACLE_GIT_STATUS}"',
    'fi',
    'case "$1" in',
    '  diff) printf \'%s\' "${ORACLE_DIFF_FILES:-}" ;;',
    '  show) printf \'%s\' "${ORACLE_SHOW_FILES:-}" ;;',
    'esac',
    '',
  ].join('\n');
}

function runCli({ args, diffFiles = [], showFiles = [], gitStatus = 0, extraEnv = {} }) {
  const tempDir = mkdtempSync(join(tmpdir(), 'openpath-ci-lane-cli-'));
  const outputPath = join(tempDir, 'github-output');
  const summaryPath = join(tempDir, 'github-summary');
  const gitPath = join(tempDir, 'git');

  try {
    writeFileSync(gitPath, fakeGitScript());
    chmodSync(gitPath, 0o755);
    writeFileSync(outputPath, '');
    writeFileSync(summaryPath, '');

    const list = (files) => (files.length > 0 ? `${files.join('\n')}\n` : '');
    const result = spawnSync(
      process.execPath,
      ['scripts/select-ci-lanes.mjs', '--output', outputPath, '--summary', summaryPath, ...args],
      {
        cwd: projectRoot,
        encoding: 'utf8',
        env: {
          ...process.env,
          PATH: `${tempDir}:${process.env.PATH}`,
          ORACLE_GIT_STATUS: String(gitStatus),
          ORACLE_DIFF_FILES: list(diffFiles),
          ORACLE_SHOW_FILES: list(showFiles),
          ...extraEnv,
        },
      }
    );

    const outputs = {};
    for (const line of readFileSync(outputPath, 'utf8').split(/\r?\n/)) {
      if (!line) {
        continue;
      }
      const separator = line.indexOf('=');
      outputs[line.slice(0, separator)] = line.slice(separator + 1);
    }

    return {
      status: result.status,
      stdout: result.stdout,
      stderr: result.stderr,
      outputs,
      summary: readFileSync(summaryPath, 'utf8'),
    };
  } finally {
    rmSync(tempDir, { recursive: true, force: true });
  }
}

describe('ci lane selector command line', () => {
  test('writes one name=value line per output and a summary with matches', () => {
    const result = runCli({
      args: [
        '--workflow',
        'e2e-tests',
        '--event',
        'push',
        '--base-sha',
        'base',
        '--head-sha',
        'head',
      ],
      diffFiles: ['linux/lib/dns.sh'],
    });

    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.outputs.linux_e2e, 'true');
    assert.equal(result.outputs.windows_e2e, 'false');
    assert.match(result.stdout, /^Changed files:\nlinux\/lib\/dns\.sh$/m);
    assert.match(result.summary, /### E2E Route Selection/);
    assert.match(result.summary, /- Linux E2E selected: true/);
    assert.match(result.summary, /linux_e2e: linux\/lib\/dns\.sh/);
  });

  test('falls back to the head commit files when the diff is empty', () => {
    const result = runCli({
      args: [
        '--workflow',
        'e2e-tests',
        '--event',
        'push',
        '--base-sha',
        'base',
        '--head-sha',
        'head',
      ],
      diffFiles: [],
      showFiles: ['windows/lib/DNS.psm1'],
    });

    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.outputs.windows_e2e, 'true');
    assert.equal(result.outputs.linux_e2e, 'false');
  });

  test('a pull request uses the pull request base and head', () => {
    const result = runCli({
      args: [
        '--workflow',
        'e2e-tests',
        '--event',
        'pull_request',
        '--pr-base-sha',
        'base',
        '--pr-head-sha',
        'head',
      ],
      diffFiles: ['linux/lib/dns.sh'],
    });

    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.outputs.linux_e2e, 'true');
    assert.match(result.summary, /- Diff base: base/);
    assert.match(result.summary, /- Diff base reason: pull_request base/);
  });

  test('a manual dispatch reads its inputs from the environment', () => {
    const result = runCli({
      args: ['--workflow', 'e2e-tests', '--event', 'workflow_dispatch'],
      extraEnv: {
        MANUAL_PLATFORM: 'windows',
        MANUAL_SUITE: 'student-policy',
        MANUAL_SSE_GROUP: 'exemptions',
      },
    });

    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.outputs.windows_student_policy, 'true');
    assert.equal(result.outputs.linux_e2e, 'false');
    assert.equal(result.outputs.windows_student_policy_sse_group, 'exemptions');
  });

  test('an invalid manual SSE group fails closed with every lane selected', () => {
    const result = runCli({
      args: [
        '--workflow',
        'e2e-tests',
        '--event',
        'workflow_dispatch',
        '--manual-platform',
        'windows',
        '--manual-suite',
        'student-policy',
        '--manual-sse-group',
        'not-a-group',
      ],
    });

    assert.equal(result.status, 0, result.stderr);
    for (const lane of E2E_LANES) {
      assert.equal(result.outputs[lane], 'true', `${lane} should be selected`);
    }
    assert.match(result.summary, /not-a-group|must be one of/);
  });

  test('a git failure fails closed with every lane selected and exit code 0', () => {
    const result = runCli({
      args: [
        '--workflow',
        'e2e-tests',
        '--event',
        'push',
        '--base-sha',
        'base',
        '--head-sha',
        'head',
      ],
      gitStatus: 1,
    });

    assert.equal(result.status, 0, result.stderr);
    for (const lane of E2E_LANES) {
      assert.equal(result.outputs[lane], 'true', `${lane} should be selected`);
    }
    assert.match(result.summary, /fake git failure/);
  });

  test('an unknown workflow exits non-zero', () => {
    const result = runCli({ args: ['--workflow', 'not-a-workflow', '--event', 'push'] });
    assert.notEqual(result.status, 0);
  });
});
